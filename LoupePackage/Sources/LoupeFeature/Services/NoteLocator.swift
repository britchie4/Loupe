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

    /// Where the note's element was when the note was made
    public init(note: Annotation) {
        self.init(frame: note.elementFrame, windowOrigin: note.windowFrame?.origin)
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
    /// Where each note's element is now, by note id. Notes Loupe hasn't checked yet are absent.
    public private(set) var locations: [UUID: NoteElementLocation] = [:]

    private let store: AnnotationStore
    private var appElement: AXUIElement?
    private var timer: Timer?
    private var isChecking = false
    /// Bumped on every start, so a check still running for an earlier app is ignored
    private var generation = 0
    private var lastWindowSearch = Date.distantPast
    /// Searches in a row that came up empty, per note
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

    /// Where to draw a note's badge: where Loupe last saw its element, or else where the
    /// element was when the note was made, moved along with the window
    public func frame(for note: Annotation, currentWindowFrame: CGRect?) -> CGRect {
        (locations[note.id] ?? NoteElementLocation(note: note)).frame(currentWindowFrame: currentWindowFrame)
    }

    /// Whether Loupe looked for a note's element and couldn't find it
    public func isMissing(_ id: UUID) -> Bool {
        locations[id]?.isMissing ?? false
    }

    /// Look for one note's element right away, searching every window if it isn't under its
    /// badge. For agent tools that need the element's current spot; blocks the main thread
    /// for as long as the search takes.
    @discardableResult
    public func locateNow(_ note: Annotation, in app: TargetApp) -> NoteElementLocation? {
        guard Self.isTrackable(note) else { return nil }
        let element = Self.makeAppElement(pid: app.id)
        if let result = ElementSearch.locate([target(for: note)], in: element, searchWindows: true) {
            apply(result, missingAfter: 1)
        }
        return locations[note.id]
    }

    /// Notes Loupe follows. Menus and menu bar items only exist while open,
    /// so their badges stay where they were made.
    nonisolated static func isTrackable(_ note: Annotation) -> Bool {
        !menuRoles.contains(note.elementRole) && !note.hierarchyPath.contains { menuRoles.contains($0.role) }
    }

    /// Roles that only exist while a menu is open
    private nonisolated static let menuRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"]

    // MARK: Checking

    private func check() {
        guard !isChecking, let appElement else { return }
        locations = locations.filter { store.note(id: $0.key) != nil }
        let targets = store.annotations.filter(Self.isTrackable).map(target(for:))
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
        let notes = Dictionary(store.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, frame) in result.found where notes[id] != nil {
            locations[id] = NoteElementLocation(frame: frame, windowOrigin: result.windowOrigin)
            misses[id] = 0
        }
        for id in result.notFound {
            guard let note = notes[id] else { continue }
            let count = (misses[id] ?? 0) + 1
            misses[id] = count
            guard count >= threshold else { continue }
            var location = locations[id] ?? NoteElementLocation(note: note)
            location.isMissing = true
            locations[id] = location
        }
    }

    private func target(for note: Annotation) -> ElementSearchTarget {
        ElementSearchTarget(
            id: note.id,
            fingerprint: ElementFingerprint(annotation: note),
            lastSeen: locations[note.id] ?? NoteElementLocation(note: note)
        )
    }

    /// An app's accessibility element that gives up waiting on a busy app after `timeout`
    static func makeAppElement(pid: pid_t, timeout: Float = messagingTimeout) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }
}

/// Lets an accessibility element cross to the background search. The reference never
/// changes, and the Accessibility API may be called from any thread.
struct UncheckedElement: @unchecked Sendable {
    let element: AXUIElement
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
    /// Notes whose element was found, and its frame in AX coordinates
    var found: [UUID: CGRect] = [:]
    /// Notes whose element Loupe looked for everywhere it could and didn't find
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
    /// - Returns: nil when the app has no windows (it's launching, quitting or minimized),
    ///   in which case nothing should change
    static func locate(_ targets: [ElementSearchTarget], in app: AXUIElement, searchWindows: Bool) -> ElementSearchResult? {
        let windows = AXRead.windows(of: app)
        guard !windows.isEmpty else { return nil }
        let windowFrame = AXRead.focusedWindow(of: app).flatMap(AXRead.frame) ?? AXRead.frame(windows[0])
        var result = ElementSearchResult(windowOrigin: windowFrame?.origin)

        var moved: [(target: ElementSearchTarget, expected: CGRect)] = []
        for target in targets {
            let expected = target.lastSeen.frame(currentWindowFrame: windowFrame)
            let spot = checkSpot(for: target.fingerprint, at: expected, in: app)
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
        let matches = searchWindowsForMatches(moved, windows: windows)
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
        checkSpot(for: fingerprint, at: frame, in: app).confident != nil
    }

    /// Check the element under a badge's spot, and a few of its ancestors
    private static func checkSpot(
        for fingerprint: ElementFingerprint,
        at expected: CGRect,
        in app: AXUIElement
    ) -> (confident: CGRect?, sameKind: CGRect?) {
        var element = AXRead.element(at: CGPoint(x: expected.midX, y: expected.midY), in: app)
        var sameKind: CGRect?
        var steps = 0
        while let current = element, steps <= ancestorsToCheck {
            if let role = AXRead.string(current, kAXRoleAttribute), role == fingerprint.role,
               let frame = AXRead.frame(current), !frame.isEmpty,
               let score = fingerprint.matchScore(AXRead.fingerprint(of: current, role: role, pathRoles: [])) {
                if score >= ElementFingerprint.confidentScore { return (frame, nil) }
                if sameKind == nil { sameKind = frame }
            }
            element = AXRead.element(current, kAXParentAttribute)
            steps += 1
        }
        return (nil, sameKind)
    }

    /// One pass through the app's windows for every element that moved. A candidate must match
    /// confidently; among several, the best score wins, then the one closest to where it was.
    private static func searchWindowsForMatches(
        _ moved: [(target: ElementSearchTarget, expected: CGRect)],
        windows: [AXUIElement]
    ) -> [UUID: CGRect] {
        let roles = Set(moved.map(\.target.fingerprint.role))
        var best: [UUID: (score: Int, distance: CGFloat, frame: CGRect)] = [:]
        var queue: [(element: AXUIElement, path: [String], depth: Int)] = windows.map { ($0, ["AXApplication"], 0) }
        var index = 0

        while index < queue.count, index < maxVisited {
            let (element, parentPath, depth) = queue[index]
            index += 1
            guard let role = AXRead.string(element, kAXRoleAttribute) else { continue }
            let path = parentPath + [role]

            if roles.contains(role), let frame = AXRead.frame(element), !frame.isEmpty {
                let candidate = AXRead.fingerprint(of: element, role: role, pathRoles: path)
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
                queue.append(contentsOf: AXRead.children(of: element).map { ($0, path, depth + 1) })
            }
        }
        return best.mapValues(\.frame)
    }
}

// MARK: - Accessibility Reading

/// Small, thread-safe readers for accessibility attributes
enum AXRead {
    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    static func windows(of app: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        element(app, kAXFocusedWindowAttribute)
    }

    /// The app's element at a screen point (AX coordinates, top-left origin)
    static func element(at point: CGPoint, in app: AXUIElement) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success else { return nil }
        return element
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func fingerprint(of element: AXUIElement, role: String, pathRoles: [String]) -> ElementFingerprint {
        ElementFingerprint(
            role: role,
            subrole: string(element, kAXSubroleAttribute),
            identifier: string(element, kAXIdentifierAttribute),
            title: string(element, kAXTitleAttribute),
            description: string(element, kAXDescriptionAttribute),
            value: role == "AXStaticText" ? string(element, kAXValueAttribute) : nil,
            pathRoles: pathRoles
        )
    }
}
