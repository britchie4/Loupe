import AppKit
@preconcurrency import ApplicationServices

// MARK: - Note Element Location

/// Where a note's element is now, as Loupe last saw it
public struct NoteElementLocation: Equatable, Sendable {
    /// The element's frame in Accessibility coordinates (top-left origin).
    /// While the element is missing, where it was last seen.
    public var frame: CGRect
    /// The top-left corner of the app's window when `frame` was measured,
    /// so the badge can follow the window between checks
    public var windowOrigin: CGPoint?
    /// Loupe looked for the element and couldn't find it
    public var isMissing: Bool

    public init(frame: CGRect, windowOrigin: CGPoint?, isMissing: Bool = false) {
        self.frame = frame
        self.windowOrigin = windowOrigin
        self.isMissing = isMissing
    }

    /// Where a note's element was when the note was made
    public init(element: NoteElement) {
        self.init(frame: element.frame, windowOrigin: element.windowFrame?.origin)
    }

    /// The frame, moved by however far the window has moved since it was measured
    /// - Parameter currentWindowFrame: The window's frame now, in the same (AX) coordinates
    public func frame(currentWindowFrame: CGRect?) -> CGRect {
        guard let windowOrigin, let current = currentWindowFrame else { return frame }
        return frame.offsetBy(dx: current.minX - windowOrigin.x, dy: current.minY - windowOrigin.y)
    }
}

// MARK: - Note Locator

/// Keeps each note's badge on its element when the app's layout changes, for example after a
/// coding agent moves a button and the app is rebuilt. About once a second while Loupe is
/// inspecting, it checks that each note's element is still under its badge, and searches the
/// app's windows for any that moved. The search runs off the main thread, so a slow app, or one
/// paused in the debugger, can't stall Loupe. It only reads; it never presses or changes anything.
@MainActor
public final class NoteLocator {
    /// Where each note's elements are now, by element id. A note's first element goes by the
    /// note's id. Elements Loupe hasn't checked yet are absent.
    public private(set) var locations: [UUID: NoteElementLocation] = [:]

    /// What a half-written new note is about, when that has to be found again. It isn't in the
    /// store yet, but Loupe follows it like the rest.
    var draftElements: [NoteElement] = []
    /// The elements Loupe has looked for since it started following this app. Where the others
    /// were seen is from before that.
    private(set) var checkedIDs: Set<UUID> = []

    private let store: AnnotationStore
    private var appElement: AXUIElement?
    private var timer: Timer?
    private var isChecking = false
    /// Bumped on every start, so a check still running for an earlier app is ignored
    private var generation = 0
    private var lastWindowSearch = Date.distantPast
    /// Searches in a row that came up empty, per element
    private var misses: [UUID: Int] = [:]

    static let checkInterval: TimeInterval = 1
    /// Searching every window costs more than checking a badge's spot, so it runs less often
    static let windowSearchInterval: TimeInterval = 2
    /// Searches in a row that must come up empty before a badge shows its element as missing,
    /// so an element that's only briefly gone (mid-animation, or the app relaunching) doesn't flicker
    static let missesBeforeMissing = 2
    /// Longest Loupe waits on the app for any one answer
    static let messagingTimeout: Float = 0.5

    public init(store: AnnotationStore) {
        self.store = store
    }

    // MARK: Following

    /// Start following the notes of the app being inspected
    public func start(app: TargetApp) {
        stop()
        generation += 1
        appElement = Self.makeAppElement(pid: app.id)
        misses = [:]
        checkedIDs = []
        lastWindowSearch = .distantPast
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        check()
    }

    /// Stop checking. Where elements were last seen is kept for the next start.
    public func stop() {
        timer?.invalidate()
        timer = nil
        appElement = nil
        isChecking = false
    }

    /// Where to mark a note's element: where Loupe last saw it, or else where it was when the
    /// note was made, moved along with the window
    public func frame(for element: NoteElement, currentWindowFrame: CGRect?) -> CGRect {
        (locations[element.id] ?? NoteElementLocation(element: element)).frame(currentWindowFrame: currentWindowFrame)
    }

    /// Where to mark a note's element, or the first of a group
    public func frame(for note: Annotation, currentWindowFrame: CGRect?) -> CGRect {
        frame(for: note.mainElement, currentWindowFrame: currentWindowFrame)
    }

    /// Whether Loupe looked for a note's element and couldn't find it
    /// - Parameter id: The element's id, which for a note's first element is the note's
    public func isMissing(_ id: UUID) -> Bool {
        locations[id]?.isMissing ?? false
    }

    /// Look for a note's elements right away, searching every window for any that aren't where
    /// they were. For agent tools that need their current spots, which are then in `locations`.
    func locateNow(_ note: Annotation, in app: TargetApp) async { await locateNow(note.elements, in: app) }

    /// - Parameter needsWindow: Without a window to look in, the elements count as missing.
    ///   Otherwise they're left as they were.
    func locateNow(_ elements: [NoteElement], in app: TargetApp, needsWindow: Bool = false) async {
        let targets = elements.filter(Self.isTrackable).map(target(for:))
        guard !targets.isEmpty else { return }
        let element = UncheckedElement(element: Self.makeAppElement(pid: app.id))
        let result = await AXWork.run(on: AXWork.search) { () -> ElementSearchResult? in
            if let result = ElementSearch.locate(targets, in: element.element, searchWindows: true) { return result }
            guard needsWindow, ElementSearch.hasNoWindow(element.element) else { return nil }
            return ElementSearchResult(notFound: Set(targets.map(\.id)))
        }
        if let result { apply(result, missingAfter: 1) }
    }

    /// Elements Loupe follows. Menus and menu bar items only exist while open,
    /// so their badges stay where they were made.
    nonisolated static func isTrackable(_ element: NoteElement) -> Bool {
        !menuRoles.contains(element.role) && !element.hierarchyPath.contains { menuRoles.contains($0.role) }
    }

    nonisolated static func isTrackable(_ note: Annotation) -> Bool { isTrackable(note.mainElement) }

    /// Roles that only exist while a menu is open
    private nonisolated static let menuRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"]

    // MARK: Checking

    /// Every element of the app's notes, and of the one being written if it has to be found again
    private var followed: [NoteElement] { store.annotations.flatMap(\.elements) + draftElements }

    private func check() {
        guard !isChecking, let appElement else { return }
        let elementIDs = store.elementIDs.union(draftElements.map(\.id))
        locations = locations.filter { elementIDs.contains($0.key) }
        let targets = followed.filter(Self.isTrackable).map(target(for:))
        guard !targets.isEmpty else { return }

        let searchWindows = Date().timeIntervalSince(lastWindowSearch) >= Self.windowSearchInterval
        let app = UncheckedElement(element: appElement)
        let generation = generation
        isChecking = true
        Task.detached(priority: .utility) { [weak self] in
            let result = ElementSearch.locate(targets, in: app.element, searchWindows: searchWindows)
            await self?.finishCheck(result, generation: generation)
        }
    }

    private func finishCheck(_ result: ElementSearchResult?, generation: Int) {
        guard generation == self.generation else { return }
        isChecking = false
        guard let result else { return }
        if result.searchedWindows { lastWindowSearch = Date() }
        apply(result, missingAfter: Self.missesBeforeMissing)
    }

    /// Record what a search found
    /// - Parameter threshold: Empty searches in a row before an element counts as missing
    func apply(_ result: ElementSearchResult, missingAfter threshold: Int) {
        let elements = Dictionary(followed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, frame) in result.found where elements[id] != nil {
            locations[id] = NoteElementLocation(frame: frame, windowOrigin: result.windowOrigin)
            misses[id] = 0
            checkedIDs.insert(id)
        }
        for id in result.notFound {
            guard let element = elements[id] else { continue }
            let count = (misses[id] ?? 0) + 1
            misses[id] = count
            guard count >= threshold else { continue }
            var location = locations[id] ?? NoteElementLocation(element: element)
            location.isMissing = true
            locations[id] = location
            checkedIDs.insert(id)
        }
    }

    private func target(for element: NoteElement) -> ElementSearchTarget {
        ElementSearchTarget(
            id: element.id,
            fingerprint: ElementFingerprint(element: element),
            lastSeen: locations[element.id] ?? NoteElementLocation(element: element)
        )
    }

    /// An app's accessibility element that gives up waiting on a busy app after `timeout`
    static func makeAppElement(pid: pid_t, timeout: Float = messagingTimeout) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }
}

// MARK: - Element Search

/// One note's element to look for
struct ElementSearchTarget: Sendable {
    let id: UUID
    let fingerprint: ElementFingerprint
    /// Where the element was last seen
    let lastSeen: NoteElementLocation
}

/// What a search found
struct ElementSearchResult: Equatable, Sendable {
    /// The top-left corner of the app's window during the search
    var windowOrigin: CGPoint?
    /// Elements that were found, and their frames in AX coordinates
    var found: [UUID: CGRect] = [:]
    /// Elements Loupe looked for everywhere it could and didn't find
    var notFound: Set<UUID> = []
    /// Whether the search went through the app's windows, not just the badges' spots
    var searchedWindows = false
}

/// Finds notes' elements in the inspected app's accessibility tree. Reads only.
enum ElementSearch {
    /// Most elements one window search examines, so huge apps can't keep it busy
    static let maxVisited = 3000
    static let maxDepth = 40
    /// How far up from the element under a badge to look, since a hit test can land on
    /// a label inside the button the note is about
    static let ancestorsToCheck = 3

    /// Look for each target's element: first under its badge, then (when `searchWindows`)
    /// through the app's windows for any that moved.
    /// - Returns: nil when the app has no windows (it's launching, quitting or minimized) or
    ///   stopped answering partway, in which case nothing should change
    static func locate(_ targets: [ElementSearchTarget], in app: AXUIElement, searchWindows: Bool) -> ElementSearchResult? {
        let reader = AXReader()
        let result = locate(targets, in: app, searchWindows: searchWindows, reader: reader)
        // An app that went quiet didn't lose its elements
        return reader.stop == nil ? result : nil
    }

    /// Whether the app says it has no windows, or all of them are in the Dock
    static func hasNoWindow(_ app: AXUIElement) -> Bool {
        let reader = AXReader()
        return reader.windows(of: app).isEmpty && reader.stop == nil
    }

    private static func locate(
        _ targets: [ElementSearchTarget],
        in app: AXUIElement,
        searchWindows: Bool,
        reader: AXReader
    ) -> ElementSearchResult? {
        let windows = reader.windows(of: app)
        guard !windows.isEmpty else { return nil }
        let windowFrame = reader.focusedWindow(of: app).flatMap(reader.frame) ?? reader.frame(windows[0])
        var result = ElementSearchResult(windowOrigin: windowFrame?.origin)

        var moved: [(target: ElementSearchTarget, expected: CGRect)] = []
        for target in targets {
            let expected = target.lastSeen.frame(currentWindowFrame: windowFrame)
            let spot = checkSpot(for: target.fingerprint, at: expected, in: app, reader: reader)
            if let frame = spot.confident {
                result.found[target.id] = frame
            } else if !target.fingerprint.hasIdentity {
                // Nothing to search for by name, so an element of the same kind at the spot is the best match
                if let frame = spot.sameKind {
                    result.found[target.id] = frame
                } else {
                    result.notFound.insert(target.id)
                }
            } else {
                moved.append((target, expected))
            }
        }

        guard searchWindows, !moved.isEmpty else { return result }
        result.searchedWindows = true
        let matches = searchWindowsForMatches(moved, windows: windows, reader: reader)
        for (target, _) in moved {
            if let frame = matches[target.id] {
                result.found[target.id] = frame
            } else {
                result.notFound.insert(target.id)
            }
        }
        return result
    }

    /// Whether the note's element is at its spot now, confidently matched. Reads only.
    static func isShowing(_ fingerprint: ElementFingerprint, at frame: CGRect, in app: AXUIElement) -> Bool {
        checkSpot(for: fingerprint, at: frame, in: app, reader: AXReader()).confident != nil
    }

    /// Check the element under a badge's spot, and a few of its ancestors
    private static func checkSpot(
        for fingerprint: ElementFingerprint,
        at expected: CGRect,
        in app: AXUIElement,
        reader: AXReader
    ) -> (confident: CGRect?, sameKind: CGRect?) {
        var element = reader.element(at: CGPoint(x: expected.midX, y: expected.midY), in: app)
        var sameKind: CGRect?
        var steps = 0
        while let current = element, steps <= ancestorsToCheck {
            if let role = reader.string(current, kAXRoleAttribute), role == fingerprint.role,
               let frame = reader.frame(current), !frame.isEmpty,
               let score = fingerprint.matchScore(reader.fingerprint(of: current, role: role, pathRoles: [])) {
                if score >= ElementFingerprint.confidentScore { return (frame, nil) }
                if sameKind == nil { sameKind = frame }
            }
            element = reader.element(current, kAXParentAttribute)
            steps += 1
        }
        return (nil, sameKind)
    }

    /// One pass through the app's windows for every element that moved. A candidate must match
    /// confidently; among several, the best score wins, then the one closest to where it was.
    private static func searchWindowsForMatches(
        _ moved: [(target: ElementSearchTarget, expected: CGRect)],
        windows: [AXUIElement],
        reader: AXReader
    ) -> [UUID: CGRect] {
        let roles = Set(moved.map(\.target.fingerprint.role))
        var best: [UUID: (score: Int, distance: CGFloat, frame: CGRect)] = [:]
        var queue: [(element: AXUIElement, path: [String], depth: Int)] = windows.map { ($0, ["AXApplication"], 0) }
        var index = 0

        while index < queue.count, index < maxVisited, reader.stop == nil {
            let (element, parentPath, depth) = queue[index]
            index += 1
            guard let role = reader.string(element, kAXRoleAttribute) else { continue }
            let path = parentPath + [role]

            if roles.contains(role), let frame = reader.frame(element), !frame.isEmpty {
                let candidate = reader.fingerprint(of: element, role: role, pathRoles: path)
                for (target, expected) in moved where target.fingerprint.role == role {
                    guard let score = target.fingerprint.matchScore(candidate),
                          score >= ElementFingerprint.confidentScore else { continue }
                    let distance = hypot(frame.midX - expected.midX, frame.midY - expected.midY)
                    if let current = best[target.id],
                       current.score > score || (current.score == score && current.distance <= distance) {
                        continue
                    }
                    best[target.id] = (score, distance, frame)
                }
            }

            if depth < maxDepth, queue.count < maxVisited {
                queue.append(contentsOf: reader.children(of: element).map { ($0, path, depth + 1) })
            }
        }
        return best.mapValues(\.frame)
    }
}
