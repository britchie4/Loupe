import AppKit
@preconcurrency import ApplicationServices

/// Keeps typing in the open note while the person clicks around in the app they're reviewing.
///
/// An app takes the keyboard as it handles a click. The click is the app's to handle, so the
/// note takes the keyboard back only once the mouse button is up, and leaves the app in front.
/// A click that selected text is the exception: the app keeps the keyboard so ⌘C copies from
/// it, and the note takes over when something has been copied, ready for ⌘V.
///
/// Only a click in the inspected app counts. The menu bar, Spotlight or another app's panel
/// may need the keyboard for itself, and taking it back would close them.
@MainActor
final class NoteKeyboard {
    /// The mouse events to pass on while a note is open
    static let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp]

    /// Moving further than this with the button down is a drag, not a shaky click
    static let dragDistance: CGFloat = 4

    /// Changes when the app is started again
    private var inspectedApp: pid_t
    private let surroundings: any NoteSurroundings
    /// The click in progress: where the button went down, in which window, and the drag count then
    private var press: (point: NSPoint, window: ClickedWindow, drags: Int)?
    /// Getting the keyboard back after the last click, until that's done
    private(set) var task: Task<Void, Never>?
    /// Holding on to the keyboard while the app starts up, until it has settled
    private(set) var opening: Task<Void, Never>?
    /// The app has a window on screen by now
    private var hasAppOpened = false
    /// The app quit, and Loupe is taking its place in front
    private var isReplacingApp = false

    /// How often to look while the app starts up, how long to keep looking once it has a window,
    /// and how long to wait for one
    static let openingPause: Duration = .milliseconds(50)
    static let openingTail: Duration = .seconds(2)
    static let openingLimit: Duration = .seconds(30)

    init(inspectedApp: pid_t, surroundings: any NoteSurroundings) {
        self.inspectedApp = inspectedApp
        self.surroundings = surroundings
    }

    /// The mouse button went down outside the note. An event meant for another app has no window
    /// here, so its location is where it was on the screen.
    func mouseWentDown(_ event: NSEvent) {
        press = nil
        let point = event.locationInWindow
        guard let window = surroundings.window(at: point), window.app == inspectedApp else { return }
        // Leave the app alone while the button is down
        stop()
        stopHoldingOn()
        press = (point, window, surroundings.dragCount)
    }

    /// The mouse button came up again, wherever the pointer is by now
    func mouseWentUp(_ event: NSEvent) {
        guard let press else { return }
        self.press = nil
        let point = event.locationInWindow
        let isDrag = hypot(point.x - press.point.x, point.y - press.point.y) > Self.dragDistance
        let maySelectText = (isDrag || event.clickCount > 1 || event.modifierFlags.contains(.shift))
            && !surroundings.isMenuOpen(in: inspectedApp)
            // Dragged by its title bar, or resized
            && surroundings.frame(of: press.window) == press.window.frame
            // Picked something up and dropped it
            && surroundings.dragCount == press.drags
        let opensMenu = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        let copies = surroundings.copyCount
        start { try await $0.takeBack(selectingFrom: maySelectText ? press.point : nil, opensMenu: opensMenu, copies: copies) }
    }

    /// The note is back on screen because the person came back to the app. A click that brought
    /// them back is the app's to handle first, like any other, and is already being seen to.
    func noteCameBack() {
        guard press == nil, task == nil else { return }
        start { try await $0.takeBack(isAppIdle: true) }
    }

    /// The app quit with the note open, and macOS is bringing the next one forward. The person may
    /// be in the middle of a word, so Loupe takes the app's place in front, with the note.
    func appDidQuit() {
        takeAppsPlace()
        start { note in
            for _ in 0..<20 {
                try await note.surroundings.pause(for: .milliseconds(50))
                if note.surroundings.isLoupeInFront, note.surroundings.noteHasKeyboard { break }
                note.takeAppsPlace()
            }
            note.isReplacingApp = false
        }
        isReplacingApp = true
    }

    /// Whether an app that comes to the front now does so because the inspected app quit. macOS can
    /// bring a few forward before it settles. A click is the person going there.
    var isTakingAppsPlace: Bool { isReplacingApp && !surroundings.isMouseDown }

    private func takeAppsPlace() {
        surroundings.bringLoupeToFront()
        surroundings.giveNoteKeyboard()
    }

    /// The app was started again with the note open, which happens each time an agent rebuilds it.
    /// An app takes the keyboard as it comes to the front, and may again as its windows open, and
    /// the person may be in the middle of a word. So the note takes it right back until the app
    /// has settled. While Loupe or another app is in front, the keyboard isn't the app's to take.
    /// - Parameters:
    ///   - app: Its process ID this time
    ///   - cameForward: It came to the front just now, which macOS may not say yet when asked
    func appIsOpening(as app: pid_t, cameForward: Bool = false) {
        if cameForward {
            // Its place in front is its own again
            if isReplacingApp { stop() }
            surroundings.giveNoteKeyboard()
        }
        guard opening == nil || app != inspectedApp else { return }
        inspectedApp = app
        hasAppOpened = false
        opening?.cancel()
        opening = Task { [weak self] in
            var waited: Duration = .zero
            var settled: Duration = .zero
            while waited < Self.openingLimit, settled < Self.openingTail {
                guard let self, !Task.isCancelled else { return }
                self.takeFromOpeningApp()
                if !self.hasAppOpened { self.hasAppOpened = self.surroundings.hasWindow(self.inspectedApp) }
                if self.hasAppOpened { settled += Self.openingPause }
                waited += Self.openingPause
                try? await self.surroundings.pause(for: Self.openingPause)
            }
            if !Task.isCancelled { self?.opening = nil }
        }
    }

    private func takeFromOpeningApp() {
        guard surroundings.isInFront(inspectedApp), !surroundings.noteHasKeyboard else { return }
        // Looking takes long enough for a letter to go astray, and an app has a window before
        // anyone can open a menu in it
        if hasAppOpened, surroundings.isMenuOpen(in: inspectedApp) { return }
        surroundings.giveNoteKeyboard()
    }

    /// Typing goes to another window now. If that's because the app quit or is starting up, rather
    /// than something the person did, the note takes it right back.
    func noteLostKeyboard() {
        guard !surroundings.isMouseDown else { return }
        if isReplacingApp {
            surroundings.giveNoteKeyboard()
        } else if opening != nil {
            takeFromOpeningApp()
        }
    }

    /// The note is making way for another app
    func stop() {
        press = nil
        task?.cancel()
        task = nil
        isReplacingApp = false
    }

    private func stopHoldingOn() {
        opening?.cancel()
        opening = nil
    }

    func noteIsClosing() {
        stop()
        stopHoldingOn()
    }

    private func start(_ work: @escaping @MainActor (NoteKeyboard) async throws -> Void) {
        stop()
        task = Task { [weak self] in
            guard let self else { return }
            try? await work(self)
            if !Task.isCancelled { self.task = nil }
        }
    }

    /// - Parameters:
    ///   - start: Where the click started, if it may have selected text
    ///   - copies: The copy count when the button came up
    ///   - isAppIdle: There was no click, so the app isn't opening a menu
    private func takeBack(
        selectingFrom start: NSPoint? = nil,
        opensMenu: Bool = false,
        copies: Int = 0,
        isAppIdle: Bool = false
    ) async throws {
        /// The app has answered since it took the keyboard, so it isn't busy opening a menu
        var isAppIdle = isAppIdle

        if let start {
            // Let the app finish with the click before asking what's selected
            try await surroundings.pause(for: .milliseconds(150))
            if await surroundings.isTextSelected(in: inspectedApp, clickedAt: start) {
                try Task.checkCancellation()
                if surroundings.noteHasKeyboard {
                    // macOS doesn't always bring an app to the front for a drag
                    await surroundings.bringToFront(inspectedApp)
                    for _ in 0..<10 where surroundings.noteHasKeyboard { try await surroundings.pause(for: .milliseconds(50)) }
                }
                while surroundings.copyCount == copies {
                    // Clicked back into the note
                    guard !surroundings.noteHasKeyboard else { return }
                    try await surroundings.pause(for: .milliseconds(50))
                }
                // ⌘V can follow right away
                isAppIdle = true
            }
        } else if opensMenu {
            // Some apps open the menu a moment after the click
            try await surroundings.pause(for: .milliseconds(300))
        }

        // An app can take the keyboard a little after the click, so keep an eye on it for half a
        // second. After that it's left alone.
        var looks = 0
        while looks < 10 {
            looks += 1
            if surroundings.isMenuOpen(in: inspectedApp) {
                // Taking the keyboard would close the menu, so wait until it's done
                looks = 0
                isAppIdle = false
            } else if surroundings.noteHasKeyboard {
                isAppIdle = false
            } else if isAppIdle {
                surroundings.giveNoteKeyboard()
                isAppIdle = false
            } else {
                // An app that's opening a menu can't answer until the menu is about to show
                await surroundings.waitForAnswer(from: inspectedApp)
                isAppIdle = true
            }
            try await surroundings.pause(for: .milliseconds(50))
        }
    }
}

// MARK: - Surroundings

/// The window a click went to
struct ClickedWindow: Equatable, Sendable {
    var number: Int
    /// The process ID of the app it belongs to
    var app: pid_t
    /// Where it was at the time
    var frame: CGRect
}

/// What the note needs to know about the rest of the Mac. Tests stand in for it.
@MainActor
protocol NoteSurroundings {
    /// Whether typing lands in the note
    var noteHasKeyboard: Bool { get }
    /// Whether a mouse button is down right now, wherever the pointer is
    var isMouseDown: Bool { get }
    /// Does nothing while the note is out of sight
    func giveNoteKeyboard()
    /// The window a click at this point goes to, in AppKit screen coordinates
    func window(at point: NSPoint) -> ClickedWindow?
    /// Where the window is now, or nil once it's closed
    func frame(of window: ClickedWindow) -> CGRect?
    /// Whether the app has a menu on screen
    func isMenuOpen(in app: pid_t) -> Bool
    func isInFront(_ app: pid_t) -> Bool
    /// Whether the app has a window on screen
    func hasWindow(_ app: pid_t) -> Bool
    /// Wait until the app isn't too busy to answer, or a second or so passes
    func waitForAnswer(from app: pid_t) async
    func bringToFront(_ app: pid_t) async
    var isLoupeInFront: Bool { get }
    func bringLoupeToFront()
    /// Whether a drag or double-click that started at this point left text selected in the app
    func isTextSelected(in app: pid_t, clickedAt point: NSPoint) async -> Bool
    /// Goes up each time something is copied, in any app
    var copyCount: Int { get }
    /// Goes up each time something is picked up to drag and drop it, in any app
    var dragCount: Int { get }
    /// Wait, or throw if the wait is no longer needed
    func pause(for duration: Duration) async throws
}

/// The real thing
struct ScreenSurroundings: NoteSurroundings {
    weak var note: NSPanel?

    var noteHasKeyboard: Bool { note?.isKeyWindow ?? false }

    var isMouseDown: Bool { NSEvent.pressedMouseButtons != 0 }

    /// The note is a non-activating panel, so it can have the keyboard while the app stays in
    /// front. Activating Loupe as well would close the app's open menus.
    func giveNoteKeyboard() {
        // Set aside for another app, the note comes back only when the person does
        guard let note, note.isVisible else { return }
        note.makeKeyAndOrderFront(nil)
    }

    func window(at point: NSPoint) -> ClickedWindow? {
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        guard number > 0, let info = Self.info(ofWindow: number),
              let app = info[kCGWindowOwnerPID as String] as? pid_t,
              let frame = Self.frame(in: info) else { return nil }
        return ClickedWindow(number: number, app: app, frame: frame)
    }

    func frame(of window: ClickedWindow) -> CGRect? {
        Self.info(ofWindow: window.number).flatMap(Self.frame(in:))
    }

    func isMenuOpen(in app: pid_t) -> Bool {
        MenuSurfaceFinder.onScreenWindows(of: app).contains { $0.layer == NSWindow.Level.popUpMenu.rawValue }
    }

    func isInFront(_ app: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == app
    }

    func hasWindow(_ app: pid_t) -> Bool {
        MenuSurfaceFinder.onScreenWindows(of: app).contains { $0.layer == NSWindow.Level.normal.rawValue }
    }

    func waitForAnswer(from app: pid_t) async {
        await AXWork.run {
            _ = AXReader(timeLimit: .seconds(1)).element(AXUIElementCreateApplication(app), kAXFocusedUIElementAttribute)
        }
    }

    func bringToFront(_ app: pid_t) async {
        await AXWork.run {
            _ = AXUIElementSetAttributeValue(AXUIElementCreateApplication(app), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    var isLoupeInFront: Bool { isInFront(ProcessInfo.processInfo.processIdentifier) }

    /// macOS declines the plain `activate()` unless the person just clicked something of Loupe's.
    /// Asking through the Accessibility API, as for another app, can freeze Loupe for a second when
    /// an app has just quit: the request holds a lock that the main thread needs to clean up after
    /// that app, and waits for the main thread.
    func bringLoupeToFront() {
        NSApp.activate(ignoringOtherApps: true)
    }

    func isTextSelected(in app: pid_t, clickedAt point: NSPoint) async -> Bool {
        // The Accessibility API measures from the top left
        let point = CGPoint(x: point.x, y: NSScreen.primaryScreenHeight - point.y)
        let controls = [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXSliderRole]
        return await AXWork.run {
            let reader = AXReader(timeLimit: .seconds(1))
            let app = AXUIElementCreateApplication(app)
            guard let focused = reader.element(app, kAXFocusedUIElementAttribute), Self.hasSelection(focused, reader) else { return false }
            // Text selected earlier stays selected while the person uses something else, so the
            // click has to have been in that text. A web page counts as one text, controls and all.
            var clicked = reader.element(at: point, in: app)
            while let element = clicked, let role = reader.string(element, kAXRoleAttribute), !controls.contains(role) {
                if element == focused { return true }
                clicked = reader.element(element, kAXParentAttribute)
            }
            return false
        }
    }

    private nonisolated static func hasSelection(_ element: AXUIElement, _ reader: AXReader) -> Bool {
        if let text = reader.string(element, kAXSelectedTextAttribute) { return !text.isEmpty }
        // A web page gives the two ends of the selection instead
        guard let range = reader.value(element, kAXSelectedTextMarkerRangeAttribute),
              CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() else { return false }
        let ends = range as! AXTextMarkerRange
        return !CFEqual(AXTextMarkerRangeCopyStartMarker(ends), AXTextMarkerRangeCopyEndMarker(ends))
    }

    var copyCount: Int { NSPasteboard.general.changeCount }
    var dragCount: Int { NSPasteboard(name: .drag).changeCount }

    func pause(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
        // It can be called off just as it ends
        try Task.checkCancellation()
    }

    private static func info(ofWindow number: Int) -> [String: Any]? {
        (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]])?.first
    }

    private static func frame(in info: [String: Any]) -> CGRect? {
        (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }
}
