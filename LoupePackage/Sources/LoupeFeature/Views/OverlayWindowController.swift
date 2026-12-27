import AppKit
import SwiftUI
import CoreVideo
import CoreGraphics
import Combine

// MARK: - Custom Window for Click Support

/// Custom NSWindow subclass that can become key even when borderless.
/// Required for transparent overlay windows to receive mouse click events.
private class OverlayWindow: NSWindow {
    /// Whether a note window is open. Clicking another element onto the note then leaves the
    /// keyboard there.
    var isNoteOpen: () -> Bool = { false }
    override var canBecomeKey: Bool { !isNoteOpen() }
    override var canBecomeMain: Bool { false }
}

// MARK: - Observable State for SwiftUI Canvas

/// Observable state class that allows SwiftUI Canvas to automatically redraw when highlightFrame changes.
/// This bridges AppKit's mouse tracking events with SwiftUI's reactive rendering system.
@Observable
class OverlayState {
    var highlightFrame: CGRect?
    /// The badge under the pointer, by its note's id
    var hoveredBadgeID: UUID?
    /// Annotation badges to render (observable so Canvas redraws when they change)
    var annotationBadges: [AnnotationBadge] = []

    var hoveredBadge: AnnotationBadge? {
        hoveredBadgeID.flatMap { id in annotationBadges.first { $0.id == id } }
    }

    // MARK: What's selected

    /// The box around what's picked, or around what the note that's open or pointed at is about
    var selectionBox: CGRect?
    /// The elements inside it when there are several, or inside the box being dragged
    var litElements: [LitElement] = []
    /// The box being dragged (in local coordinates)
    var draggedBox: CGRect?

    /// Everything that's selected, one frame for each element that's in view
    var selectedFrames: [CGRect] {
        litElements.isEmpty ? [selectionBox].compactMap { $0 } : litElements.map(\.frame)
    }
}

/// Controller for the transparent overlay window that draws element highlights
@MainActor
public final class OverlayWindowController: NSWindowController {

    private let inspector: AccessibilityInspector
    /// The app being inspected. It's replaced when the app is restarted while a note is half-written.
    private var targetApp: TargetApp
    private let settings: LoupeSettings
    /// Finds where notes' elements are now, so badges follow elements that moved
    private let noteLocator: NoteLocator?
    /// Runs once per display frame, only while something is moving (see `updateTrackingSpeed`)
    private var displayLink: CVDisplayLink?
    private let overlayState = OverlayState()

    // MARK: Following the window

    /// The app's window as last read (AX coordinates). While the app isn't answering, this is
    /// where the window was.
    private var appWindowFrame: CGRect?
    private var isReadingWindowFrame = false
    /// What the overlay window was last placed over, and where that put it
    private var placement: (target: CGRect, overlay: NSRect)?
    /// Follow every display frame until then, since the window moved a moment ago
    private var smoothTrackingEnd = Date.distantPast
    /// How long after the window last moved Loupe keeps following it every frame
    private static let smoothTrackingTail: TimeInterval = 1

    // MARK: Reading what's under the pointer

    /// Where to read next (AX coordinates). Moves that arrive during a read replace each other,
    /// so a slow app gets one question at a time, always about the latest spot.
    private var pointToRead: CGPoint?
    private var isReadingElement = false
    /// The pointer is over the app, so what a read finds should be highlighted
    private var isPointerOverApp = false
    private var isClosed = false

    /// Local event monitor for capturing mouse clicks at the application level
    private var clickMonitor: Any?
    /// Redraws badges when notes change, including changes made by an agent
    private var notesSubscription: AnyCancellable?

    /// Whether inspection mode is active (controlled externally via toggle)
    public var isInspectionActive = false {
        didSet {
            guard isInspectionActive != oldValue else { return }
            applyMouseHandling()

            if isInspectionActive {
                installClickMonitor()
            } else {
                removeClickMonitor()
                // Clear highlight and hide label when deactivating
                clearHighlight()
                cancelSelecting()
            }
        }
    }

    /// Reference to self for CVDisplayLink callback (must be unowned to avoid retain cycle)
    private var displayLinkContext: DisplayLinkContext?

    /// Store for annotations on inspected elements (injected from coordinator)
    public let annotationStore: AnnotationStore

    /// Workspace notification observers for app activation tracking
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Controller for showing annotation popovers
    private let popoverController: AnnotationPopoverController

    /// Controller for floating element label
    private let elementLabelController = ElementLabelWindowController()

    /// Tracks whether the annotation popover is currently active (modal state)
    /// When true, hover highlighting and click-to-inspect are blocked,
    /// and the overlay window ignores mouse events so clicks reach the popover.
    /// Stays true while the note is set aside for another app, so it keeps what it's about.
    private var isPopoverActive = false {
        didSet {
            guard isPopoverActive != oldValue else { return }
            // When popover is active, let mouse events pass through the overlay
            // to reach the PopoverPanel
            applyMouseHandling()
        }
    }

    /// A note window is on screen, not set aside while the person uses another app
    private var isNoteShowing: Bool { isPopoverActive && !popoverController.isSetAside }

    /// Called when a note's window opens or comes back, with the note's id
    public var onNoteOpened: ((UUID) -> Void)?

    /// Called to bring the inspected app to the front
    public var onReturnToApp: (() -> Void)?

    /// The note whose window is on screen, if any
    public var openNoteID: UUID? { popoverController.openNoteID }

    /// Open a note's window from outside the overlay, for example from a notification.
    /// A half-written note goes first, and this one opens as soon as that's added or cancelled.
    public func showNote(id: UUID) {
        Task { [weak self] in
            guard let self else { return }
            await self.readPlaces(forNote: id)
            guard !self.isClosed else { return }
            if self.hasUnfinishedNote, self.popoverController.shownNoteID != id {
                self.nextNoteID = id
            } else {
                self.openNote(id: id)
            }
        }
    }

    /// Place the overlay, so a note opens where its element is now
    /// - Parameter id: The note, or nil for a new one
    private func readPlaces(forNote id: UUID?) async {
        if menuSurface == nil, !appIsMenuBarOnly {
            didReadWindowFrame(await inspector.readTargetWindowFrame())
        }
        // As inspecting starts, the menu bar icons haven't been read yet
        if menuBarIcons.isEmpty, let note = id.flatMap(annotationStore.note(id:)), isInDropdown(note),
           let app = inspector.quickTargetAppElement.map(UncheckedElement.init) {
            menuBarIcons = await AXWork.run { MenuBarNoteGrouping.icons(of: app.element) }
        }
    }

    /// Callback triggered when user presses Escape to collapse the toolbar
    /// This allows the coordinator to handle the collapse and cleanup properly
    public var onRequestCollapse: (() -> Void)?

    /// Windows whose frames should be excluded from mouse event processing.
    /// Mouse moves and clicks within these windows will be passed through.
    private var exclusionWindows: [NSWindow] = []

    // MARK: Picking elements

    /// What the new note will be about: the element that was clicked, or everything picked so far
    private var selection: NoteSelection
    /// The mouse button is down on the inspected app. Letting go makes it a click or a box.
    private var press: Press?
    /// A box that was let go of, while the last of what it touches is still being read
    private var finishingBox: Press?
    /// Everything that would be picked if the box ended now
    private var boxed: [PickedElement] = []
    /// ⌘ or ⇧ is held, so a click or a box adds to what's picked
    private var isAddKeyDown = false
    /// The element whose name the pointer is over in the note window
    private var pointedElementID: UUID?

    /// Container view that wraps NSHostingView (unflipped, for correct popover positioning)
    private var containerView: NSView?

    // MARK: Coming back to a note

    /// Heading for the half-written note that was set aside while the person used another app
    private var comingBack: Task<Void, Never>?
    /// Loupe is bringing the inspected app forward for that note, so it isn't a click that does
    private var isBringingAppForward = false
    /// When the mouse was last used on Loupe's toolbar, in seconds since the Mac started
    private var toolbarUsedAt: TimeInterval = 0

    // MARK: Keeping a half-written note

    /// Where each app's half-written note is kept, so it's still there after inspecting stops
    var drafts: NoteDraftStore?
    /// Called when the person is done with the open note: it was added, cancelled or closed
    var onNoteClosed: (() -> Void)?
    /// The inspected app has quit, and the half-written note is waiting for it to come back
    private var isAppGone = false
    /// The app that came to the front last, by its process ID
    private var frontApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
    /// Looking for what a reopened note is about, before showing it
    private var finding: Task<Void, Never>?
    /// The open note was reopened, or its app was restarted. Loupe then looks for what it's about,
    /// and puts the note beside whatever turns up.
    private var findsNoteElements = false
    /// What hasn't turned up yet
    private var lostElementIDs: Set<UUID> = []
    /// What the open note was last put beside (AX coordinates)
    private var noteArea: CGRect?
    /// The note to open after the half-written one
    private var nextNoteID: UUID?

    // MARK: Menus and dropdowns

    /// The menu or dropdown the inspected app has open, if any. While one is open the overlay
    /// covers it instead of the app's window, sits just above it, and lets every click through
    /// so the menu keeps working. Space adds the note there, since a click would choose the item.
    private var menuSurface: MenuSurface?
    /// Looks for open menus a few times a second
    private var surfaceTimer: Timer?
    /// Where the pointer was at the last frame. While a menu is open the overlay gets no mouse
    /// events, so each display frame checks whether the pointer moved.
    private var lastPointerLocation: NSPoint?
    /// Counts the notes inside the app's menus on its menu bar icons while the menus are closed
    private let menuBarBadges = MenuBarNoteBadgesController()
    /// The app's menu bar icons as last read, so counts redraw without asking the app again
    private var menuBarIcons: [MenuBarItemIcon] = []
    private var lastMenuBarIconRead = Date.distantPast
    private var isReadingMenuBarIcons = false
    /// Space adds a note to the menu item under the pointer. Held only while a menu is open
    /// and no note window is, so spaces type normally everywhere else.
    private let menuNoteKey = GlobalHotKey(.noteInMenu)
    /// Escape stops inspecting, while the inspected app or Loupe is in front
    private let stopKey = GlobalHotKey(.stopInspecting)
    /// The pointer is over the open menu. Space is held only then, so typing elsewhere still
    /// gets its spaces.
    private var isPointerOverMenu = false
    /// Notes confirmed to be on the open menu's items. Other menus' notes can sit at the same
    /// spot (neighbouring menu bar icons, a closed submenu), so a matching frame isn't enough.
    private var notesInOpenMenu: Set<UUID> = []
    /// Counts the checks for them, so a slow one can't overwrite a newer one's answer
    private var menuNotesCheck = 0
    /// Whether the app lives only in the menu bar, read again as Loupe checks for menus, since
    /// apps can gain a Dock icon (say, while their Settings window is open) and lose it again
    private var appIsMenuBarOnly: Bool
    /// Where each display's menu bar is, kept current with the menu checks
    private var menuBarStrips = MenuBarGeometry.currentStrips()
    /// Loupe's own menus (the toolbar's right-click menu) are open, so Escape should close them
    private var isTrackingOwnMenu = false
    /// Key-window and menu notifications from Loupe's own windows
    private var ownWindowObservers: [NSObjectProtocol] = []

    public init(
        inspector: AccessibilityInspector,
        targetApp: TargetApp,
        annotationStore: AnnotationStore,
        settings: LoupeSettings,
        noteLocator: NoteLocator? = nil
    ) {
        self.inspector = inspector
        self.targetApp = targetApp
        self.popoverController = AnnotationPopoverController(inspectedApp: targetApp.id)
        self.annotationStore = annotationStore
        self.settings = settings
        self.noteLocator = noteLocator
        self.appIsMenuBarOnly = targetApp.isMenuBarOnlyNow
        self.selection = NoteSelection(read: inspector.readDetails)

        // Create a transparent, borderless window (using custom subclass for click support)
        let window = OverlayWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.ignoresMouseEvents = true  // Start in pass-through mode
        window.acceptsMouseMovedEvents = true  // Required to receive mouseMoved events
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        super.init(window: window)

        setupOverlayContent()
        followTarget()
        setupTracking()
        setupWorkspaceObservers()
        startSurfaceTracking()
        stopKey.onPress = { [weak self] in
            self?.handleEscape()
        }
        menuNoteKey.onPress = { [weak self] in
            self?.captureUnderPointer()
        }
        popoverController.takesMissedPick = { [weak self] location in
            self?.pickMissedClick(at: location) ?? false
        }
        popoverController.onTextChange = { [weak self] in
            self?.keepDraft()
        }
        window.isNoteOpen = { [weak self] in
            self?.popoverController.isOpen ?? false
        }

        notesSubscription = annotationStore.$annotations
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.menuSurface != nil { self.findNotesInOpenMenu() }
                    self.updateAnnotationBadges()
                    self.updateMenuBarBadges(redraw: true)
                    // Keep an open note window in step with changes made by an agent
                    self.popoverController.notesDidChange(self.annotationStore.annotations)
                }
            }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Exclusion Zones

    /// Add a window whose frame should be excluded from mouse event processing.
    /// Mouse moves and clicks within this window's frame will be passed through.
    public func addExclusionWindow(_ window: NSWindow) {
        if !exclusionWindows.contains(window) {
            exclusionWindows.append(window)
        }
    }

    /// Check if a screen location is within any exclusion window
    private func isLocationInExclusionZone(_ screenLocation: NSPoint) -> Bool {
        for exclusionWindow in exclusionWindows {
            if exclusionWindow.isVisible && exclusionWindow.frame.contains(screenLocation) {
                return true
            }
        }
        return false
    }

    /// Check if the target app's window is the frontmost window at the given screen position.
    /// Asks the window server which window a mouse-down at this position would hit, so
    /// invisible click-through windows from other apps (screen recorders, dimmers,
    /// annotation tools) don't count as covering the target app.
    private func isTargetAppWindowFrontmostAt(_ screenLocation: NSPoint) -> Bool {
        guard let overlayWindowNumber = window?.windowNumber else { return false }

        return Self.isTargetWindowFrontmost(
            targetPid: targetApp.id,
            loupePid: ProcessInfo.processInfo.processIdentifier,
            overlayWindowNumber: overlayWindowNumber,
            windowBelow: { windowNumber in
                // Takes AppKit screen coordinates (bottom-left origin), which screenLocation already uses
                NSWindow.windowNumber(at: screenLocation, belowWindowWithWindowNumber: windowNumber)
            },
            ownerOf: Self.windowOwner(of:)
        )
    }

    /// Owner names of system utilities whose windows should never block inspection
    /// (Screenshot app creates full-screen windows for screen recording)
    private nonisolated static let ignoredWindowOwnerNames: Set<String> = ["Screenshot", "screencaptureui"]

    /// Decide whether the first window a click would hit belongs to the target app.
    /// Walks down from the top, looking through Loupe's overlay and ignored system utilities.
    /// Interactive Loupe windows (toolbar, popovers) block, as does any other app's window.
    /// - Parameters:
    ///   - windowBelow: Returns the window a click would hit below the given window number
    ///     (0 = from the top), or 0 when there is none. Click-through windows are never returned.
    ///   - ownerOf: Returns the owner of a window number, or nil if unknown.
    nonisolated static func isTargetWindowFrontmost(
        targetPid: pid_t,
        loupePid: pid_t,
        overlayWindowNumber: Int,
        windowBelow: (Int) -> Int,
        ownerOf: (Int) -> WindowOwner?
    ) -> Bool {
        var searchBelow = 0

        // Safety limit to prevent infinite loops
        for _ in 0..<32 {
            let windowNumber = windowBelow(searchBelow)
            guard windowNumber > 0, windowNumber != searchBelow else { return false }
            searchBelow = windowNumber

            if windowNumber == overlayWindowNumber { continue }
            guard let owner = ownerOf(windowNumber) else { continue }
            if owner.pid == loupePid { return false }
            if ignoredWindowOwnerNames.contains(owner.name) { continue }

            return owner.pid == targetPid
        }

        return false
    }

    /// Look up which app owns a window
    private nonisolated static func windowOwner(of windowNumber: Int) -> WindowOwner? {
        guard let infoList = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowNumber)) as? [[String: Any]],
              let info = infoList.first,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t else {
            return nil
        }
        return WindowOwner(pid: pid, name: info[kCGWindowOwnerName as String] as? String ?? "")
    }

    // MARK: - Setup

    private func setupOverlayContent() {
        let overlayView = OverlayView(
            overlayState: overlayState,
            onMouseMoved: { [weak self] location in self?.handleMouseMoved(location) },
            onBadgeOpen: { [weak self] noteID in self?.openNote(id: noteID) },
            onEscape: { [weak self] in self?.handleEscape() }
        )

        // Create a container view to wrap NSHostingView
        // This allows us to add anchor subviews for popover positioning
        // (NSHostingView doesn't support adding subviews directly)
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let hostingView = NSHostingView(rootView: overlayView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hostingView)

        // Pin hosting view to fill container
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: container.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        window?.contentView = container
        self.containerView = container
    }

    /// Make the display link that follows a moving window. It stays stopped until something moves.
    private func setupTracking() {
        // Use CVDisplayLink for frame-perfect synchronization with display refresh.
        // Without one, the overlay still follows at the pace of the menu checks.
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard let displayLink = link else { return }
        self.displayLink = displayLink

        // Create context to pass self reference to C callback
        displayLinkContext = DisplayLinkContext(controller: self)

        let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, context in
            guard let context = context else { return kCVReturnSuccess }
            let linkContext = Unmanaged<DisplayLinkContext>.fromOpaque(context).takeUnretainedValue()

            Task { @MainActor in
                linkContext.controller?.frameTick()
            }

            return kCVReturnSuccess
        }

        let contextPointer = Unmanaged.passUnretained(displayLinkContext!).toOpaque()
        CVDisplayLinkSetOutputCallback(displayLink, callback, contextPointer)
    }

    /// Follow every display frame only while it matters: the mouse button is down (a window may
    /// be being dragged), the window moved a moment ago, or a menu is open. The rest of the time
    /// the checks for menus, a few times a second, keep the overlay in place, so Loupe and the
    /// inspected app both rest.
    private func updateTrackingSpeed() {
        guard let displayLink else { return }
        let wantsEveryFrame = Self.followsEveryFrame(
            isMenuOpen: menuSurface != nil,
            // A press on the overlay is a click or a box, which doesn't move the window
            isMouseButtonDown: NSEvent.pressedMouseButtons != 0 && press == nil,
            smoothTrackingEnd: smoothTrackingEnd,
            now: Date()
        )
        guard wantsEveryFrame != CVDisplayLinkIsRunning(displayLink) else { return }
        if wantsEveryFrame {
            CVDisplayLinkStart(displayLink)
        } else {
            CVDisplayLinkStop(displayLink)
        }
    }

    nonisolated static func followsEveryFrame(
        isMenuOpen: Bool,
        isMouseButtonDown: Bool,
        smoothTrackingEnd: Date,
        now: Date
    ) -> Bool {
        isMenuOpen || isMouseButtonDown || now < smoothTrackingEnd
    }

    /// Once per display frame, while something is moving: follow the window or open menu, and
    /// while a menu is open (when the overlay gets no mouse events) follow the pointer
    private func frameTick() {
        guard !isClosed else { return }
        followTarget()
        guard let surface = menuSurface else { return }
        let location = NSEvent.mouseLocation
        guard location != lastPointerLocation else { return }
        lastPointerLocation = location
        handleMouseMoved(location)
        let isOver = surface.frame.contains(CGPoint(x: location.x, y: NSScreen.primaryScreenHeight - location.y))
        if isOver != isPointerOverMenu {
            isPointerOverMenu = isOver
            applyMouseHandling()
        }
    }

    private func setupWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter

        // Monitor when any app becomes active to show/hide overlay appropriately
        let activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            // An app that has quit can come to the front for a moment too
            guard pid > 0 else { return }
            let notesKey = AnnotationStore.appKey(bundleIdentifier: app.bundleIdentifier, appName: app.localizedName ?? "Unknown")
            MainActor.assumeIsolated { self?.keepKeyboard(from: pid, notesKey: notesKey) }
            Task { @MainActor in self?.appDidActivate(pid, notesKey: notesKey) }
        }
        workspaceObservers.append(activateObserver)

        // Loupe's own popovers (the app picker, Settings) and menus take keyboard focus from
        // the inspection; Escape should close them rather than stop inspecting
        let local = NotificationCenter.default
        let refresh: @Sendable (Notification) -> Void = { [weak self] note in
            let began = note.name == NSMenu.didBeginTrackingNotification
            let ended = note.name == NSMenu.didEndTrackingNotification
            Task { @MainActor in
                guard let self else { return }
                if began { self.isTrackingOwnMenu = true }
                if ended { self.isTrackingOwnMenu = false }
                self.applyMouseHandling()
            }
        }
        ownWindowObservers = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification
        ].map { local.addObserver(forName: $0, object: nil, queue: .main, using: refresh) }
    }

    /// An app came to the front. When that's because the inspected app quit or is starting again,
    /// the person may be in the middle of a word, so the note's keyboard comes before the rest.
    private func keepKeyboard(from pid: pid_t, notesKey: String) {
        guard !isClosed, hasUnfinishedNote else { return }
        if isAppBack(pid, notesKey: notesKey) {
            popoverController.appDidReturn(as: pid, cameForward: true)
        } else if didAppQuit(leaving: pid) {
            popoverController.keepWriting()
        }
    }

    /// Whether this app came to the front because the inspected one quit
    private func didAppQuit(leaving pid: pid_t) -> Bool {
        guard pid != targetApp.id else { return false }
        return frontApp == targetApp.id && targetApp.hasQuit || popoverController.isTakingAppsPlace
    }

    /// Whether this is the inspected app, started again after it quit. An agent can do that so
    /// quickly that Loupe hasn't heard about the first part yet.
    private func isAppBack(_ pid: pid_t, notesKey: String) -> Bool {
        notesKey == targetApp.notesKey && pid != targetApp.id && (isAppGone || targetApp.hasQuit)
    }

    /// An app came to the front, so show the overlay or make way
    private func appDidActivate(_ pid: pid_t, notesKey: String) {
        guard !isClosed else { return }
        let hasQuit = didAppQuit(leaving: pid)
        frontApp = pid
        // Escape belongs to Loupe only while the inspected app or Loupe is in front
        applyMouseHandling()

        if hasUnfinishedNote, isAppBack(pid, notesKey: notesKey) {
            // `appDidReturn(as:)` is about to say so
            appDidQuit()
        } else if hasUnfinishedNote, hasQuit {
            appDidQuit()
        } else if pid == targetApp.id {
            window?.orderFront(nil)
            followTarget()
            appCameForward()
        } else if pid == ProcessInfo.processInfo.processIdentifier {
            // Clear highlights but keep the overlay visible. This prevents highlighting Loupe's
            // own UI elements while allowing users to interact with Loupe's main window.
            // Pressing the mouse button is what brings Loupe forward, and what was highlighted
            // then is what the click is about.
            guard press == nil else { return }
            clearHighlight()
            loupeCameForward()
        } else {
            clearHighlight()
            cancelSelecting()
            stopComingBack()
            popoverController.setAside()
            window?.orderOut(nil)
        }
    }

    // MARK: Coming back to a note

    /// Loupe hears about a click a few milliseconds after the app it was in has come forward
    private static let clickDelay: Duration = .milliseconds(50)

    /// The inspected app came to the front, so the half-written note that was set aside comes back.
    ///
    /// If a click did this, the app handles it before the note takes the keyboard, and the note
    /// may cover what was clicked. So hear about the click first, unless it was Loupe that
    /// brought the app forward.
    private func appCameForward() {
        comeBack(after: isBringingAppForward ? .zero : Self.clickDelay) { $0.bringNoteBack() }
    }

    /// Loupe came to the front. It's usually Loupe that ⌘Tab leads back to, since Loupe was in
    /// front while the note was being written, so go on to the note.
    ///
    /// Not after a click on the toolbar, which may be to copy notes for an agent in the app the
    /// person is using, or when one of Loupe's own windows opened.
    private func loupeCameForward() {
        // Already on the way there
        guard comingBack == nil else { return }
        comeBack(after: Self.clickDelay) { overlay in
            let clickedToolbar = ProcessInfo.processInfo.systemUptime - overlay.toolbarUsedAt < 1
            if !clickedToolbar, !overlay.isLoupeBusy { overlay.returnToNote() }
        }
    }

    /// Head for the note that was set aside after a moment, unless the person has moved on by then
    private func comeBack(after delay: Duration, _ action: @escaping @MainActor (OverlayWindowController) -> Void) {
        comingBack?.cancel()
        comingBack = nil
        guard popoverController.isSetAside else { return }
        comingBack = Task { [weak self] in
            try? await Task.sleep(for: delay)
            // One that was just reopened comes up beside its element, which takes a moment to find
            for _ in 0..<20 where self?.finding != nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard !Task.isCancelled, let self else { return }
            self.comingBack = nil
            if self.popoverController.isSetAside { action(self) }
        }
    }

    /// The person has moved on
    private func stopComingBack() {
        comingBack?.cancel()
        comingBack = nil
        isBringingAppForward = false
    }

    /// Take the person back to the note that was set aside
    private func returnToNote() {
        if appIsMenuBarOnly || isAppGone {
            // There's no window to bring forward, so the note is written with Loupe in front
            NSApp.activate()
            comeBack(after: .zero) { $0.bringNoteBack() }
        } else if isAppInFront {
            comeBack(after: .zero) { $0.bringNoteBack() }
        } else {
            // The note comes back with the app
            isBringingAppForward = true
            onReturnToApp?()
        }
    }

    /// Show the note that was set aside again
    private func bringNoteBack() {
        isBringingAppForward = false
        // The pointer may have passed over something on the way back
        clearHighlight()
        setHoveredBadge(nil)
        popoverController.bringBack()
        applyMouseHandling()
        updateSelection()
        // An agent may have asked something on it in the meantime, and that's on screen now
        if let openNoteID { onNoteOpened?(openNoteID) }
    }

    private var isAppInFront: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp.id
    }

    // MARK: Keeping a half-written note

    /// Closing the open note now would lose something the person typed
    var hasUnfinishedNote: Bool { popoverController.unsavedText != nil }

    /// Keep what's typed so far with the app it's about. Once the note is added or cancelled,
    /// there's nothing left to keep.
    private func keepDraft() {
        // Everything Loupe closes itself, when inspecting stops, stays kept
        guard !isClosed, let drafts else { return }
        let draft = popoverController.unsavedText.map { text in
            guard let noteID = popoverController.shownNoteID else {
                return NoteDraft(
                    text: text,
                    elements: selection.elements.map(\.details),
                    windowTitle: selection.windowTitle,
                    canPickMore: popoverController.takesMoreElements
                )
            }
            return NoteDraft(text: text, noteID: noteID)
        }
        drafts.keep(draft, for: targetApp.notesKey)
    }

    /// Open the note, reply or edit that was left half-written in this app, if there is one. It
    /// comes back the way one that was set aside for another app does.
    /// - Returns: Whether there is one. The app then comes to the front with it.
    func reopenDraft() -> Bool {
        guard let draft = drafts?.draft(for: targetApp.notesKey) else { return false }
        if let id = draft.noteID {
            guard annotationStore.note(id: id) != nil else {
                // Deleted since, so there's nothing left to reply to
                drafts?.keep(nil, for: targetApp.notesKey)
                return false
            }
            openNote(id: id, unfinished: draft.text)
        } else {
            selection = NoteSelection(draft: draft, read: inspector.readDetails)
            openNewNote(canPickMore: draft.canPickMore, unfinished: draft.text)
        }
        guard isPopoverActive else { return false }

        findNoteElements()
        finding = Task { [weak self, noteLocator, elements = noteElementsToFind, app = targetApp] in
            await self?.readPlaces(forNote: draft.noteID)
            await noteLocator?.locateNow(elements, in: app, needsWindow: true)
            guard let self, !self.isClosed else { return }
            self.updateAnnotationBadges()
            self.putNoteBesideElements()
            self.finding = nil
        }
        returnToNote()
        return true
    }

    /// The inspected app quit while a note is half-written. The note stays open, since the app is
    /// often back in a moment: an agent that rebuilds it quits it and opens it again.
    func appDidQuit() {
        guard !isAppGone else { return }
        isAppGone = true
        stopComingBack()
        selection.appDidQuit()
        cancelBox()
        press = nil
        clearHighlight()
        setHoveredBadge(nil)
        menuBarIcons = []
        updateMenuBarBadges(redraw: true)
        window?.orderOut(nil)
    }

    /// The inspected app was started again while a note is half-written, so the note goes on with
    /// the app as it is now
    func appDidReturn(as app: TargetApp) {
        // It may have been replaced before Loupe heard that it quit
        appDidQuit()
        isAppGone = false
        targetApp = app
        appIsMenuBarOnly = app.isMenuBarOnlyNow
        findNoteElements()
        popoverController.appDidReturn(as: app.id)
        // It can come to the front before Loupe hears that it's running
        if isAppInFront { appDidActivate(app.id, notesKey: app.notesKey) }
    }

    /// What the open note is about, leaving out anything that was picked just now
    private var noteElementsToFind: [NoteElement] {
        let elements = popoverController.shownNoteID.map { annotationStore.note(id: $0)?.elements ?? [] }
        return (elements ?? selection.elementsToFind).filter(NoteLocator.isTrackable)
    }

    /// Look for what the open note is about, since the app has quit since that was picked
    private func findNoteElements() {
        findsNoteElements = true
        noteLocator?.draftElements = selection.elementsToFind
        lostElementIDs = Set(noteElementsToFind.map(\.id))
    }

    /// See what has turned up, and put the note beside it
    private func checkLostElements() {
        // Behind another app's windows there's nothing to put it beside yet
        guard findsNoteElements, let noteLocator, window?.isVisible == true || popoverController.isSetAside else { return }
        let ids = noteElementsToFind.map(\.id)
        for id in ids where noteLocator.checkedIDs.contains(id) {
            if let location = noteLocator.locations[id] {
                selection.didLook(for: id, location, currentWindowFrame: appWindowFrame)
            }
        }
        let wereLost = lostElementIDs
        lostElementIDs = Set(ids.filter { !noteLocator.checkedIDs.contains($0) || noteLocator.isMissing($0) })
        if ids.contains(where: { wereLost.contains($0) && !lostElementIDs.contains($0) }) {
            putNoteBesideElements()
        }
    }

    /// Put the open note beside what it's about, if that isn't where it was
    private func putNoteBesideElements() {
        let note = popoverController.shownNoteID.flatMap(annotationStore.note(id:))
        let area = note.map(areaOfNote) ?? selection.area(leavingOut: lostElementIDs)
        guard area != noteArea, let place = notePlace(
            beside: area,
            isGroup: note?.isGroup ?? (selection.elements.count > 1),
            number: note.map(numberFrame(of:)) ?? newNumberFrame
        ) else { return }
        noteArea = area
        popoverController.move(besideElementFrame: place.frame, preferredEdge: place.edge)
    }

    /// Keep the overlay over an open menu or dropdown, else over the app's window. The window's
    /// frame is read off the main thread, one read at a time, so an app that isn't answering
    /// leaves the overlay where it was rather than freezing Loupe.
    private func followTarget() {
        guard !isClosed, !isAppGone else { return }
        if let menuSurface {
            place(over: menuSurface.frame)
        } else if appIsMenuBarOnly {
            // A menu-bar-only app has no window, so with its menus closed the overlay steps
            // aside, where it can't catch any clicks
            if window?.isVisible == true { window?.orderOut(nil) }
        } else if !isReadingWindowFrame {
            isReadingWindowFrame = true
            Task { [weak self, inspector] in
                let frame = await inspector.readTargetWindowFrame()
                self?.isReadingWindowFrame = false
                self?.didReadWindowFrame(frame)
            }
        }
    }

    private func didReadWindowFrame(_ frame: CGRect?) {
        // A menu may have opened, or inspecting stopped, while the app was answering
        guard !isClosed, !isAppGone, let frame else { return }
        if appWindowFrame != frame {
            if let old = appWindowFrame { selection.windowDidMove(from: old, to: frame) }
            appWindowFrame = frame
            smoothTrackingEnd = Date(timeIntervalSinceNow: Self.smoothTrackingTail)
            updateTrackingSpeed()
        }
        guard menuSurface == nil, !appIsMenuBarOnly else { return }
        place(over: frame)
    }

    /// Put the overlay window over a frame in AX coordinates, if it isn't there already
    private func place(over targetFrame: CGRect) {
        guard let window, let appKitFrame = convertAXFrameToScreen(targetFrame) else { return }
        // Compare where the window ended up too: macOS may adjust a frame, or move the window
        // itself when displays change
        if placement?.target != targetFrame || placement?.overlay != window.frame {
            window.setFrame(appKitFrame, display: true)
            placement = (targetFrame, window.frame)
        }
        updateAnnotationBadges()
    }

    /// Convert an AX frame (top-left origin) to AppKit screen coordinates (bottom-left origin)
    private func convertAXFrameToScreen(_ axFrame: CGRect) -> CGRect? {
        NSScreen.appKitFrame(fromAX: axFrame)
    }

    /// Convert an AX frame (top-left origin) to overlay-local coordinates for SwiftUI Canvas (top-left origin)
    private func convertAXFrameToLocal(_ axFrame: CGRect) -> CGRect? {
        guard let window = window else { return nil }
        let primaryHeight = NSScreen.primaryScreenHeight
        guard primaryHeight > 0 else { return nil }
        let windowFrame = window.frame

        // Window's top edge in AX coordinates (distance from top of primary screen to top of window)
        let windowTopInAX = primaryHeight - windowFrame.maxY

        // Convert to local coordinates (both AX and SwiftUI Canvas use top-left origin)
        let localFrame = CGRect(
            x: axFrame.origin.x - windowFrame.origin.x,
            y: axFrame.origin.y - windowTopInAX,
            width: axFrame.width,
            height: axFrame.height
        )

        // Debug: show conversion details (only when clicking to reduce spam)
        // print("[Loupe] convertAXFrameToLocal: windowFrame=\(windowFrame), windowTopInAX=\(windowTopInAX)")

        return localFrame
    }

    /// Convert a rect from overlay-local coordinates (top-left origin, used by SwiftUI Canvas)
    /// to view coordinates (bottom-left origin, used by NSView/NSPopover positioning)
    private func convertLocalToViewCoordinates(_ localRect: CGRect) -> CGRect? {
        guard let contentView = window?.contentView else { return nil }
        let viewHeight = contentView.bounds.height

        // Flip Y: in top-left origin, Y increases downward
        // In bottom-left origin, Y increases upward
        // newY = viewHeight - localY - rectHeight
        return CGRect(
            x: localRect.origin.x,
            y: viewHeight - localRect.origin.y - localRect.height,
            width: localRect.width,
            height: localRect.height
        )
    }

    /// Force a refresh of annotation badge positions (call after window is fully shown)
    public func refreshAnnotationBadges() {
        followTarget()
    }

    /// Update cached annotation badge positions in local coordinates
    private func updateAnnotationBadges() {
        // Notes inside menus show only while their menu is open; window notes only while none is
        let surface = menuSurface
        // Menu notes stay where they were made, so only window notes need the window's frame
        let currentWindowFrame = surface == nil ? appWindowFrame : nil
        var badges = annotationStore.annotations.compactMap { annotation -> AnnotationBadge? in
            guard isInDropdown(annotation) == (surface != nil) else { return nil }
            // Only notes on the menu that's open, not another one that happens to be closed
            if surface != nil, !notesInOpenMenu.contains(annotation.id) { return nil }
            return badge(for: annotation, currentWindowFrame: currentWindowFrame, isInMenu: surface != nil)
        }
        // Notes on the same element would all land on that one corner, hiding all but one
        for (index, position) in Self.spreadBadgePositions(badges.map(\.position)).enumerated() {
            badges[index].position = position
        }
        // Runs several times a second, so redraw only when a badge actually changed
        if badges != overlayState.annotationBadges { overlayState.annotationBadges = badges }
        checkLostElements()
        updateSelection()
        // Keep an open note window's "can't find this element" line in step with its badge
        let missing = badges.flatMap(\.elements).filter(\.isMissing).map(\.id)
        popoverController.elementsMissingDidChange(Set(missing + selection.elements.filter(\.isMissing).map(\.id)))
    }

    /// A note's number, on the corner of what the note is about
    private func badge(for annotation: Annotation, currentWindowFrame: CGRect?, isInMenu: Bool) -> AnnotationBadge? {
        let elements = annotation.elements.map { element in
            // Where the element is now (it may have moved since the note was made), else where it was
            let location = noteLocator?.locations[element.id] ?? NoteElementLocation(element: element)
            return AnnotationBadge.Element(
                id: element.id,
                frameAX: location.frame(currentWindowFrame: currentWindowFrame),
                isMissing: location.isMissing,
                isStacked: element.isStacked
            )
        }
        let marked = AnnotationBadge.located(elements).compactMap { element in
            convertAXFrameToLocal(element.frameAX).map { (frame: $0, isStacked: element.isStacked) }
        }
        guard let window, !marked.isEmpty else { return nil }
        return AnnotationBadge(
            id: annotation.id,
            number: annotation.badgeNumber,
            position: Self.badgePosition(on: marked, in: window.frame.size),
            text: annotation.text,
            elementName: annotation.displayLabel(style: settings.namingStyle),
            status: annotation.status,
            statusLabel: NoteAttention(note: annotation).label,
            elements: elements,
            missingNotice: Self.missingNotice(missing: elements.filter(\.isMissing).count, of: elements.count),
            openHint: isInMenu ? Self.menuOpenHint : Self.clickToOpenHint
        )
    }

    /// How far the box is from the elements in it when there are several, so their own outlines
    /// have room
    nonisolated static let groupMargin: CGFloat = 6

    /// The box around what's selected: just outside it, and inside the window, so its outline
    /// shows on every side. Nil when none of it is in view.
    /// - Parameters: Both in overlay-local coordinates
    nonisolated static func selectionBox(around elements: [CGRect], in overlay: CGSize) -> CGRect? {
        let window = CGRect(origin: .zero, size: overlay)
        let inView = elements.reduce(CGRect.null) { $0.union($1) }.intersection(window)
        guard !inView.isEmpty else { return nil }
        let margin = elements.count > 1 ? groupMargin : 2
        let box = inView.insetBy(dx: -margin, dy: -margin).intersection(window.insetBy(dx: 3, dy: 3))
        return box.isEmpty ? nil : box
    }

    /// Where a note's number goes: on the top-right corner of the box around its element, clear of
    /// the words in it. With several elements it's on the one nearest the box's corner, since the
    /// corner itself can be empty, or over something the note isn't about.
    /// - Parameters: Both in overlay-local coordinates
    nonisolated static func badgePosition(on elements: [(frame: CGRect, isStacked: Bool)], in overlay: CGSize) -> CGPoint {
        let window = CGRect(origin: .zero, size: overlay)
        let inView = elements
            .map { (frame: $0.frame.intersection(window), isStacked: $0.isStacked) }
            .filter { !$0.frame.isEmpty }
        let area = inView.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        func distance(_ frame: CGRect) -> CGFloat { hypot(area.maxX - frame.maxX, frame.minY - area.minY) }
        guard let element = inView.min(by: { distance($0.frame) < distance($1.frame) }) else {
            // Nothing's in view, so the number isn't either
            let area = elements.map(\.frame).reduce(CGRect.null) { $0.union($1) }
            return CGPoint(x: area.maxX, y: area.minY)
        }
        let frame = element.frame
        var position = CGPoint(x: frame.maxX + 2, y: frame.minY - 2)
        if element.isStacked {
            // On a line between two rows it wouldn't be clear which one it's about, so it goes inside
            let inset = min(10, frame.height / 2)
            position = CGPoint(x: frame.maxX - inset, y: frame.minY + inset)
        } else if frame.width > frame.height * 1.5 {
            // A short line of text ends right at its edge, and the number would hide the last letter
            position.x += min(8, max(0, 24 - frame.height))
        }
        // Far enough inside the window to be whole
        let radius = AnnotationBadge.size / 2 + 3
        return CGPoint(
            x: max(radius, min(position.x, overlay.width - radius)),
            y: max(radius, min(position.y, overlay.height - radius))
        )
    }

    /// The spot a number takes up with the white ring around it
    /// - Parameter center: What `badgePosition` returns
    nonisolated static func numberFrame(at center: CGPoint) -> CGRect {
        let reach = AnnotationBadge.size / 2 + 1
        return CGRect(x: center.x - reach, y: center.y - reach, width: reach * 2, height: reach * 2)
    }

    /// What a badge's tooltip says while Loupe can't find some of what its note is about
    nonisolated static func missingNotice(missing: Int, of count: Int) -> String? {
        guard missing > 0 else { return nil }
        if count == 1 { return "Can't find this element on screen right now" }
        return missing == count
            ? "Can't find these elements on screen right now"
            : "Can't find \(missing) of these \(count) elements on screen right now"
    }

    /// Give every badge its own spot when several notes share an element. Badges arrive oldest
    /// first; the newest keeps the element's corner and older ones step to the left, so each
    /// number stays visible and opens its own note.
    /// - Parameters:
    ///   - corners: Where each badge would sit by itself, in overlay-local coordinates
    ///   - spacing: Distance between neighbouring badges (a little less than a badge's width)
    nonisolated static func spreadBadgePositions(_ corners: [CGPoint], spacing: CGFloat = 16) -> [CGPoint] {
        var result = corners
        var grouped = Set<Int>()
        for first in corners.indices where !grouped.contains(first) {
            let group = corners.indices.filter { index in
                index >= first && !grouped.contains(index)
                    && abs(corners[index].x - corners[first].x) < 2
                    && abs(corners[index].y - corners[first].y) < 2
            }
            grouped.formUnion(group)
            for (order, index) in group.enumerated() {
                result[index].x = corners[first].x - CGFloat(group.count - 1 - order) * spacing
            }
        }
        return result
    }

    // MARK: - Mouse Handling

    /// Install application-level event monitor to capture mouse clicks.
    /// This bypasses view hierarchy hit-testing issues with transparent overlay windows.
    private func installClickMonitor() {
        clickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .flagsChanged]
        ) { [weak self] event in
            guard let self, self.isInspectionActive else { return event }
            if event.type != .flagsChanged, let window = event.window, self.exclusionWindows.contains(window) {
                self.toolbarUsedAt = event.timestamp
            }
            switch event.type {
            case .leftMouseDown: self.mouseDown(at: Self.screenLocation(of: event), adds: Self.isAddKey(event.modifierFlags))
            case .leftMouseDragged: self.mouseDragged(to: Self.screenLocation(of: event))
            case .leftMouseUp: self.mouseUp()
            case .flagsChanged: self.addKeyMayHaveChanged()
            default: break
            }
            // IMPORTANT: Do NOT consume the click (return nil). On macOS 14+,
            // NSApp.activate() only succeeds when macOS registers recent user
            // interaction with the app's windows. If we consume the click, it
            // never reaches the window and activation is silently declined.
            return event
        }
    }

    /// Where a click or drag happened. In a quick drag the pointer has already moved on by the
    /// time Loupe hears about it, so asking where it is now would start the box in the wrong place.
    private static func screenLocation(of event: NSEvent) -> NSPoint {
        event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }

    /// Remove the click event monitor when inspection mode is deactivated
    private func removeClickMonitor() {
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
    }

    private func handleMouseMoved(_ screenLocation: NSPoint) {
        // Block hover highlighting while a note is on screen, except to show what ⌘-click would
        // add to it
        guard !isNoteShowing || isPicking else { return }

        guard let point = updateHover(at: screenLocation) else {
            clearHighlight()
            return
        }
        if isAddKeyDown, let picked = selection.element(at: point) {
            // Already lit, and a click takes it off again
            clearHighlight()
            showLabel(for: [picked], hint: Self.removeHint)
            return
        }
        isPointerOverApp = true
        readElement(at: point)
    }

    /// Work out what the pointer is over, without asking the inspected app anything, and note
    /// the badge under it if there is one
    /// - Returns: Where to read the app's element (AX coordinates), or nil when the pointer is
    ///   over a badge, Loupe's toolbar, another app or nothing
    private func updateHover(at screenLocation: NSPoint) -> CGPoint? {
        guard isOverTargetApp(screenLocation) else {
            setHoveredBadge(nil)
            return nil
        }
        // While picking, badges don't get in the way of the elements they sit on.
        // Later badges are drawn on top, so where two overlap the top one wins.
        let localPoint = isAddKeyDown ? nil : convertScreenToLocal(screenLocation)
        let badge = localPoint.flatMap { point in
            overlayState.annotationBadges.last { $0.hitTestRect.contains(point) }
        }
        setHoveredBadge(badge?.id)
        return badge == nil ? axPoint(screenLocation) : nil
    }

    /// Whether a click here would be on the inspected app: within the overlay, which is sized to
    /// match the app's window, and not on Loupe's toolbar or a window in front of the app's
    private func isOverTargetApp(_ screenLocation: NSPoint) -> Bool {
        guard let window, window.frame.contains(screenLocation) else { return false }
        return !isLocationInExclusionZone(screenLocation) && isTargetAppWindowFrontmostAt(screenLocation)
    }

    private func setHoveredBadge(_ id: UUID?) {
        guard overlayState.hoveredBadgeID != id else { return }
        overlayState.hoveredBadgeID = id
        // Pointing at a note's number shows what the note is about
        updateSelection()
    }

    /// Convert a screen point (AppKit, bottom-left origin) to AX coordinates (top-left origin)
    private func axPoint(_ screenPoint: NSPoint) -> CGPoint {
        CGPoint(x: screenPoint.x, y: NSScreen.primaryScreenHeight - screenPoint.y)
    }

    /// Read the element at a point off the main thread, then highlight it
    private func readElement(at point: CGPoint) {
        pointToRead = point
        guard !isReadingElement else { return }
        isReadingElement = true
        Task { [weak self, inspector] in
            while let point = self?.pointToRead {
                self?.pointToRead = nil
                let reading = await inspector.readElement(at: point)
                self?.showHighlight(for: reading.element)
            }
            self?.isReadingElement = false
        }
    }

    /// Highlight the element under the pointer and show its name beside it
    private func showHighlight(for element: AXElementInfo?) {
        // The pointer may have left the app, a box started, or a note window opened, while it was
        // being read
        guard !isClosed, isPointerOverApp, box == nil, !isNoteShowing || isPicking else { return }
        inspector.setCurrentElement(element)
        guard let element else {
            overlayState.highlightFrame = nil
            elementLabelController.hide()
            return
        }

        overlayState.highlightFrame = convertAXFrameToLocal(element.frame)
        // Show element label near the element (convert AX frame to screen coordinates)
        if let screenFrame = convertAXFrameToScreen(element.frame) {
            elementLabelController.show(
                for: element,
                highlightFrame: screenFrame,
                namingStyle: settings.namingStyle,
                hint: hoverHint
            )
        }
    }

    /// Take the highlight and its label down, and ignore any read still on its way
    private func clearHighlight() {
        isPointerOverApp = false
        pointToRead = nil
        overlayState.highlightFrame = nil
        elementLabelController.hide()
    }

    /// Convert screen coordinates (AppKit, bottom-left origin) to local overlay coordinates (top-left origin)
    private func convertScreenToLocal(_ screenPoint: NSPoint) -> CGPoint? {
        guard let window = window else { return nil }

        // First convert screen to window coordinates
        let windowPoint = window.convertPoint(fromScreen: screenPoint)

        // Window uses bottom-left origin, but our local coordinates use top-left origin
        // to match the SwiftUI Canvas coordinate system
        let windowHeight = window.frame.height
        return CGPoint(x: windowPoint.x, y: windowHeight - windowPoint.y)
    }

    /// Delete an annotation by ID
    private func deleteAnnotation(id: UUID) {
        annotationStore.removeAnnotation(id: id)
        updateAnnotationBadges()
        setHoveredBadge(nil)
    }

    /// Open a saved note to edit it, read replies, or delete it
    /// - Parameters:
    ///   - areaAX: Where to open it, when the caller knows what the badge was on
    ///     (a menu can close between pressing Space on a badge and the window opening)
    ///   - unfinished: A reply or an edit that was left half-written. The window then waits out of
    ///     sight until the note comes back.
    private func openNote(id: UUID, areaAX: CGRect? = nil, unfinished: NoteText? = nil) {
        guard !isPopoverActive,
              let note = annotationStore.annotations.first(where: { $0.id == id }) else {
            return
        }
        cancelSelecting()

        let area = areaAX ?? areaOfNote(note)
        guard let place = notePlace(beside: area, isGroup: note.isGroup, number: numberFrame(of: note)) else { return }

        setHoveredBadge(nil)
        isPopoverActive = true
        noteArea = area

        popoverController.showNote(
            note,
            forElementFrame: place.frame,
            preferredEdge: place.edge,
            summary: NoteElementSummary(annotation: note),
            unfinished: unfinished,
            onPointAtElement: { [weak self] elementID in
                self?.pointedElementID = elementID
                self?.updateSelection()
            },
            onEdit: { [weak self] text in
                guard let self else { return nil }
                self.annotationStore.updateAnnotation(id: id, text: text)
                self.updateAnnotationBadges()
                return self.annotationStore.note(id: id)
            },
            onReply: { [weak self] text in
                guard let self else { return nil }
                let updated = self.annotationStore.addUserReply(id: id, text: text)
                self.updateAnnotationBadges()
                return updated
            },
            onDelete: { [weak self] in
                self?.deleteAnnotation(id: id)
            },
            onDismiss: { [weak self] in
                self?.noteWindowDidClose()
            }
        )
        updateSelection()
        let elements = overlayState.annotationBadges.first { $0.id == id }?.elements ?? []
        popoverController.elementsMissingDidChange(Set(elements.filter(\.isMissing).map(\.id)))
        if openNoteID != nil { onNoteOpened?(id) }
    }

    /// Around everything a saved note is about, as far as Loupe can find it. A note inside a
    /// closed menu has no badge on screen, so that's its menu bar icon. AX coordinates.
    private func areaOfNote(_ note: Annotation) -> CGRect {
        overlayState.annotationBadges.first { $0.id == note.id }?.areaAX ?? frameForNoteWithoutBadge(note)
    }

    private func noteWindowDidClose() {
        isPopoverActive = false
        // A box may still be on its way to the note that was open
        cancelBox()
        startOver()
        onNoteClosed?()

        guard let id = nextNoteID else { return }
        nextNoteID = nil
        DispatchQueue.main.async { [weak self] in
            // Not when it closed because the person went to another app
            guard let self, !self.isClosed, self.isAppInFront || NSApp.isActive else { return }
            self.openNote(id: id)
        }
    }

    /// Where the note window goes for what the note is about: the frame to put it beside (AppKit
    /// screen coordinates), and on which side
    /// - Parameter number: The spot for the note's number, which the window doesn't cover either
    private func notePlace(beside areaAX: CGRect, isGroup: Bool, number: CGRect?) -> (frame: CGRect, edge: NSRectEdge)? {
        guard var area = convertAXFrameToScreen(areaAX) else { return nil }
        if isGroup { area = area.insetBy(dx: -Self.groupMargin, dy: -Self.groupMargin) }
        let number = number ?? area
        let edge = isGroup ? edgeWithRoom(beside: area.union(number)) : preferredPopoverEdge(for: area)
        return (Self.extended(area, past: number, on: edge), edge)
    }

    /// What a note is about, made larger to take in its number too, but only in the direction the
    /// window opens in. The window stays centered on what the note is about.
    nonisolated static func extended(_ area: CGRect, past number: CGRect, on edge: NSRectEdge) -> CGRect {
        let both = area.union(number)
        switch edge {
        case .minY, .maxY: return CGRect(x: area.minX, y: both.minY, width: area.width, height: both.height)
        default: return CGRect(x: both.minX, y: area.minY, width: both.width, height: area.height)
        }
    }

    /// The spot for the number of a note about these (AppKit screen coordinates). It's kept free
    /// while a new note is written too: another note's number may be there already, and the window
    /// opens in the same place once this one has its own.
    /// - Parameters:
    ///   - elements: In AX coordinates
    ///   - badge: Where the note's number is, in overlay-local coordinates, if it has one. That's
    ///     further to the left when there are newer notes about the same.
    private func numberFrame(on elements: [(frame: CGRect, isStacked: Bool)], badge: CGPoint? = nil) -> CGRect? {
        guard let overlay = window?.frame else { return nil }
        let marked = elements.compactMap { element in
            convertAXFrameToLocal(element.frame).map { (frame: $0, isStacked: element.isStacked) }
        }
        guard !marked.isEmpty else { return nil }
        let corner = Self.badgePosition(on: marked, in: overlay.size)
        let spot = Self.numberFrame(at: corner).union(Self.numberFrame(at: badge ?? corner))
        return CGRect(x: overlay.minX + spot.minX, y: overlay.maxY - spot.maxY, width: spot.width, height: spot.height)
    }

    /// The spot of a saved note's number, or nil when it isn't on screen
    private func numberFrame(of note: Annotation) -> CGRect? {
        guard let badge = overlayState.annotationBadges.first(where: { $0.id == note.id }) else { return nil }
        return numberFrame(on: AnnotationBadge.located(badge.elements).map { ($0.frameAX, $0.isStacked) }, badge: badge.position)
    }

    /// The spot for the number of the new note, as far as Loupe can find what it's about
    private var newNumberFrame: CGRect? {
        numberFrame(on: selection.located(leavingOut: lostElementIDs).map { ($0.visibleFrame, $0.details.isStacked) })
    }

    /// Which side of a group the note window opens on, so it doesn't cover what the note is about
    private func edgeWithRoom(beside area: CGRect) -> NSRectEdge {
        let screen = NSScreen.screen(containing: area) ?? window?.screen ?? NSScreen.main
        return Self.edgeWithRoom(beside: area, in: screen?.visibleFrame ?? .zero)
    }

    /// The first side with room for a note window: right, left, below, then above. The right
    /// again when none has any, since the window then has to cover something.
    /// - Parameters: Both in AppKit screen coordinates (bottom-left origin)
    nonisolated static func edgeWithRoom(beside area: CGRect, in visible: CGRect) -> NSRectEdge {
        // A little more than the note window and its gap take
        let needed = CGSize(width: 356, height: 270)
        if visible.maxX - area.maxX >= needed.width { return .maxX }
        if area.minX - visible.minX >= needed.width { return .minX }
        if area.minY - visible.minY >= needed.height { return .maxY }
        if visible.maxY - area.maxY >= needed.height { return .minY }
        return .maxX
    }

    /// Pick which side of an element the popover opens on, so it stays on screen
    private func preferredPopoverEdge(for elementScreenFrame: CGRect) -> NSRectEdge {
        let screenFrame = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let topThreshold = screenFrame.maxY - 150  // Near top of screen (within ~150px of menu bar)
        let bottomThreshold = screenFrame.minY + 200  // Near bottom of screen
        let rightThreshold = screenFrame.maxX - (screenFrame.width * 0.3)

        if elementScreenFrame.midY > topThreshold {
            return .maxY  // Near top: show below element
        } else if elementScreenFrame.midY < bottomThreshold {
            return .minY  // Near bottom: show above element
        } else if elementScreenFrame.maxX > rightThreshold {
            return .minX  // Near right edge: show to the left
        } else {
            return .maxX  // Default: show to the right
        }
    }

    // MARK: - Clicks and Boxes

    /// One press of the mouse button on the inspected app, from going down to letting go
    @MainActor
    private final class Press {
        /// Where the button went down, and where the pointer has got to (screen coordinates)
        let start: NSPoint
        var end: NSPoint
        /// ⌘ or ⇧ was held, so this adds to what's picked
        let adds: Bool
        /// The element under the pointer when the button went down
        let element: Task<AXElementInfo?, Never>
        /// Reads what the box touches, once the press has turned into one
        var scan: WindowScan?

        init(at point: NSPoint, adds: Bool, element: Task<AXElementInfo?, Never>) {
            start = point
            end = point
            self.adds = adds
            self.element = element
        }
    }

    /// How far the pointer moves with the button down before a click turns into a box
    nonisolated static let boxThreshold: CGFloat = 4

    /// The box being dragged, or just let go of
    private var box: Press? { press?.scan != nil ? press : finishingBox }

    /// The mouse button went down. On the inspected app that starts a click or a box; anywhere
    /// else (the toolbar, a window in front) it isn't the overlay's.
    private func mouseDown(at location: NSPoint, adds: Bool) {
        addKeyMayHaveChanged()
        // The popover's own click monitor handles click-outside behavior
        guard !isPopoverActive || isPicking, isOverTargetApp(location) else { return }

        cancelBox()
        NSApp.activate()

        // Which badge is under the click itself. The one last pointed at may have moved since,
        // or the pointer may have left it faster than Loupe heard.
        _ = updateHover(at: location)
        if !adds, let badge = overlayState.hoveredBadge {
            // Deferred to the next run loop cycle, by which time the app should be active
            DispatchQueue.main.async { [weak self] in self?.openNote(id: badge.id) }
            return
        }

        // Usually the highlighted element is the one clicked. If the pointer only just got here
        // and the highlight hasn't caught up, read this spot.
        let element: Task<AXElementInfo?, Never>
        if isPointerOverApp, !isReadingElement, overlayState.highlightFrame != nil, let current = inspector.currentElement {
            element = Task { current }
        } else {
            let point = axPoint(location)
            element = Task { [inspector] in await inspector.readElement(at: point).element }
        }
        press = Press(at: location, adds: adds, element: element)
        applyMouseHandling()
    }

    private func mouseDragged(to location: NSPoint) {
        guard let press else { return }
        press.end = location
        if press.scan == nil {
            guard hypot(press.end.x - press.start.x, press.end.y - press.start.y) >= Self.boxThreshold else { return }
            clearHighlight()
            press.scan = inspector.scanWindow(at: axPoint(press.start)) { [weak self, weak press] in
                // More of the window has been read, so the box may catch more
                if let self, let press, self.box === press { self.updateBox() }
            }
        }
        updateBox()
    }

    private func mouseUp() {
        guard let press else { return }
        self.press = nil
        if let scan = press.scan {
            finishBox(press, scan: scan)
        } else {
            finishClick(press)
        }
        applyMouseHandling()
    }

    /// What the box covers, in AX coordinates
    private func area(of box: Press) -> CGRect {
        BoxRules.box(from: axPoint(box.start), to: axPoint(box.end))
    }

    /// What a box catches, from what's been read so far
    private func caught(by box: Press) -> [PickedElement] {
        (box.scan?.caught(by: area(of: box)) ?? []).map { PickedElement($0, windowFrame: appWindowFrame) }
    }

    /// Draw the box, light up what it catches so far and say what that is
    private func updateBox() {
        guard let box, let window else { return }
        // Kept inside the window, so its outline shows on every side
        let visible = CGRect(origin: .zero, size: window.frame.size).insetBy(dx: 1, dy: 1)
        overlayState.draggedBox = convertAXFrameToLocal(area(of: box))?.intersection(visible)
        boxed = NoteSelection.adding(caught(by: box), to: selection.elements)
        updateSelection()
        showLabel(for: boxed, besidePointer: true)
    }

    /// Pick what the box caught, once the last of what it touches has been read
    private func finishBox(_ box: Press, scan: WindowScan) {
        finishingBox = box
        Task { [weak self] in
            guard let area = self?.area(of: box) else { return }
            await scan.settle(for: area)
            // Escape, another app coming forward or a new press may have ended it in the meantime
            guard let self, self.finishingBox === box else { return }
            let caught = self.caught(by: box)
            self.cancelBox()
            self.selection.add(caught)
            self.selectionDidChange()
        }
    }

    /// Take the box down without picking anything
    private func cancelBox() {
        guard let box else { return }
        box.scan?.cancel()
        finishingBox = nil
        press = nil
        boxed = []
        overlayState.draggedBox = nil
        elementLabelController.hide()
        updateSelection()
    }

    private func finishClick(_ press: Press) {
        // With ⌘ or ⇧, clicking something that's picked takes it off again
        if press.adds, let picked = selection.element(at: axPoint(press.start)) {
            unpick(picked.id)
            return
        }
        let selection = selection
        Task { [weak self] in
            guard let element = await press.element.value,
                  // The picks this was for may have been cancelled, or become a note
                  let self, !self.isClosed, self.selection === selection,
                  press.adds || (selection.isEmpty && !self.isPopoverActive) else { return }
            selection.add([PickedElement(element)])
            self.selectionDidChange()
        }
    }

    /// A ⌘-click that came so soon after the key that the overlay couldn't take it. It went to
    /// the app below, but it was still meant for the note.
    /// - Returns: Whether it was on the inspected app, so meant for the note at all
    private func pickMissedClick(at location: NSPoint) -> Bool {
        guard isOverTargetApp(location) else { return false }
        let point = axPoint(location)
        let element = Task { [inspector] in await inspector.readElement(at: point).element }
        finishClick(Press(at: location, adds: true, element: element))
        return true
    }

    // MARK: - Picking Several Elements

    /// ⌘ and ⇧ both add to what's picked, as they do in Finder and in drawing apps
    nonisolated static func isAddKey(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.command) || flags.contains(.shift)
    }

    /// A click or a box would add to the note that's being written
    private var isPicking: Bool {
        popoverController.canPickMore && (isAddKeyDown || press != nil)
    }

    /// Light up what's picked, and let the overlay take clicks, while ⌘ or ⇧ is held. When it's
    /// let go, the note opens on what was picked.
    private func addKeyMayHaveChanged() {
        let isDown = isInspectionActive && menuSurface == nil && Self.isAddKey(NSEvent.modifierFlags)
        guard isDown != isAddKeyDown else { return }
        isAddKeyDown = isDown
        applyMouseHandling()
        // Its tooltip would be in the way, and a click now picks the element under it
        if isDown { setHoveredBadge(nil) }

        if !isDown, isPopoverActive {
            // The highlight was only showing what a click would add
            clearHighlight()
        } else if !isDown, !selection.isEmpty, box == nil {
            openNewNote()
        } else if overlayState.highlightFrame != nil {
            // Same element, but its label says something else now
            showHighlight(for: inspector.currentElement)
        }
    }

    /// More or fewer elements are picked: light them up, and open the note or bring it up to date
    private func selectionDidChange() {
        if selection.elements.count > 1 { settings.hasPickedSeveral = true }
        updateSelection()
        if isPopoverActive {
            elementLabelController.hide()
            popoverController.elementsDidChange(newNoteSummary)
            keepDraft()
        } else if isAddKeyDown {
            clearHighlight()
            showLabel(for: selection.elements, hint: letGoHint, besidePointer: true)
        } else {
            openNewNote()
        }
    }

    /// Take an element off the new note
    private func unpick(_ id: UUID) {
        // A note has to be about something, so taking the last one off closes it
        if isPopoverActive, selection.elements.count == 1 {
            popoverController.dismissUnlessTyping()
            return
        }
        selection.remove(id)
        selectionDidChange()
    }

    /// Forget what's picked
    private func startOver() {
        selection = NoteSelection(read: inspector.readDetails)
        pointedElementID = nil
        findsNoteElements = false
        lostElementIDs = []
        noteLocator?.draftElements = []
        updateSelection()
    }

    /// Let go of a box, or of picks that haven't become a note yet. A click the app hasn't
    /// answered for yet is forgotten too.
    private func cancelSelecting() {
        cancelBox()
        press = nil
        guard !isPopoverActive else { return }
        if !selection.isEmpty { elementLabelController.hide() }
        startOver()
    }

    /// Escape lets go of a box or picks first, and stops inspecting when there are none
    private func handleEscape() {
        if box != nil || (!isPopoverActive && !selection.isEmpty) {
            cancelSelecting()
        } else {
            onRequestCollapse?()
        }
    }

    /// Show what's picked so far, or what the note that's open or pointed at is about: a box
    /// around all of it, and an outline on each element when there are several
    private func updateSelection() {
        var selected: [(id: UUID, frame: CGRect, isStacked: Bool)] = []
        let picked = box == nil ? selection.elements : boxed
        if !picked.isEmpty {
            if Self.outlinesPicked(isMenuOpen: menuSurface != nil, isNoteOpen: isPopoverActive, canPickMore: popoverController.canPickMore) {
                selected = picked.filter { !lostElementIDs.contains($0.id) }.map { ($0.id, $0.visibleFrame, $0.details.isStacked) }
            }
        } else if let noteID = popoverController.openNoteID ?? overlayState.hoveredBadgeID,
                  let badge = overlayState.annotationBadges.first(where: { $0.id == noteID }) {
            selected = badge.elements.filter { !$0.isMissing }.map { ($0.id, $0.frameAX, $0.isStacked) }
        }

        // Pointing at an element's name in the note window shows which one it is
        let pointedAt = selected.contains { $0.id == pointedElementID } ? pointedElementID : nil
        let elements = selected.compactMap { element in
            convertAXFrameToLocal(element.frame).map { frame in
                LitElement(
                    frame: frame,
                    isStacked: element.isStacked,
                    emphasis: pointedAt == nil ? .normal : (element.id == pointedAt ? .pointedAt : .faded)
                )
            }
        }
        // The box being dragged is drawn instead until the button is let go
        let selectionBox = box == nil ? Self.selectionBox(around: elements.map(\.frame), in: window?.frame.size ?? .zero) : nil
        if selectionBox != overlayState.selectionBox { overlayState.selectionBox = selectionBox }
        // One element needs no outline of its own, since the box is around it
        let litElements = elements.count > 1 || box != nil ? elements : []
        if litElements != overlayState.litElements { overlayState.litElements = litElements }
    }

    /// Whether what's picked shows. Not while the app has a menu open: what's picked is behind it,
    /// and the overlay covers just the menu then, so it would show a cut-off piece of the outline on
    /// top. Nor once a note about something in a menu is open, since that closes the menu.
    nonisolated static func outlinesPicked(isMenuOpen: Bool, isNoteOpen: Bool, canPickMore: Bool) -> Bool {
        !isMenuOpen && (!isNoteOpen || canPickMore)
    }

    /// Say what's picked, or which element a click would take off
    private func showLabel(for elements: [PickedElement], hint: String? = nil, besidePointer: Bool = false) {
        guard !elements.isEmpty else {
            elementLabelController.hide()
            return
        }
        let text = elements.map(\.details).displayLabel(style: settings.namingStyle)
        if besidePointer {
            elementLabelController.show(text, hint: hint, beside: box?.end ?? NSEvent.mouseLocation)
        } else if let frame = convertAXFrameToScreen(elements[0].visibleFrame) {
            elementLabelController.show(text, hint: hint, above: frame)
        }
    }

    /// The hover label's second line: how to make a note here, when a plain click isn't all there is
    private var hoverHint: String? {
        // In a menu a click chooses the item, so say how to add a note instead
        if menuSurface != nil { return popoverController.isSetAside ? Self.unfinishedNoteHint : Self.menuNoteHint }
        if isAddKeyDown { return Self.addHint }
        return settings.hasPickedSeveral ? nil : Self.dragHint
    }

    private var letGoHint: String {
        NSEvent.modifierFlags.contains(.command) ? "Let go of ⌘ to write the note" : "Let go of ⇧ to write the note"
    }

    /// Shown until the person has picked several elements once
    nonisolated static let dragHint = "Click for one, drag for several"
    nonisolated static let addHint = "Click to add"
    nonisolated static let removeHint = "Click to remove"

    // MARK: - New Notes

    private var newNoteSummary: NoteElementSummary {
        NoteElementSummary(elements: selection.elements.map(\.details), appName: targetApp.name)
    }

    /// Open the window for writing a new note on what's picked
    /// - Parameters:
    ///   - canPickMore: Whether more elements can be added while the note is written
    ///   - unfinished: What was typed before, for a note that was left half-written. The window
    ///     then waits out of sight until the note comes back.
    private func openNewNote(canPickMore: Bool = true, unfinished: NoteText? = nil) {
        guard !isClosed, !isPopoverActive, !selection.isEmpty,
              let place = notePlace(beside: selection.area, isGroup: selection.elements.count > 1, number: newNumberFrame) else {
            return
        }
        // What's picked stays lit instead
        clearHighlight()

        // Enter modal state before showing popover
        isPopoverActive = true
        noteArea = selection.area

        popoverController.showNewNote(
            forElementFrame: place.frame,
            preferredEdge: place.edge,
            summary: newNoteSummary,
            canPickMore: canPickMore,
            unfinished: unfinished,
            onRemoveElement: { [weak self] id in self?.unpick(id) },
            onPointAtElement: { [weak self] id in
                self?.pointedElementID = id
                self?.updateSelection()
            },
            onAdd: { [weak self] text in self?.addNote(text) },
            onDismiss: { [weak self] in
                // Exit modal state when popover closes.
                // Don't activate target app here - Loupe should retain focus
                // for the entire inspection session. Focus is only released
                // when the user collapses the toolbar (exits inspection mode).
                self?.noteWindowDidClose()
            }
        )
        updateSelection()
    }

    /// Save the new note. Everything it keeps about its elements was read while the person
    /// typed; in a slow app the last of it may still be on the way, and the note waits for that.
    private func addNote(_ text: String) {
        let selection = selection
        let store = annotationStore
        let app = targetApp
        Task { [weak self] in
            let elements = await selection.finished()
            guard let first = elements.first else { return }
            store.addNote(
                text,
                on: first,
                and: Array(elements.dropFirst()),
                windowTitle: selection.windowTitle,
                appName: app.name,
                bundleIdentifier: app.bundleIdentifier
            )
            self?.updateAnnotationBadges()
        }
    }

    // MARK: - Menus and Dropdowns

    /// What the hover label says in a menu, where a click would choose the item
    nonisolated static let menuNoteHint = "Press the spacebar to add a note"
    /// The same, while a half-written note is set aside. That one comes first.
    nonisolated static let unfinishedNoteHint = "Press the spacebar to finish your note"
    /// How a badge's note opens: by clicking it, or in a menu by pressing the spacebar over it
    nonisolated static let clickToOpenHint = "Click to open."
    nonisolated static let menuOpenHint = "Press the spacebar to open."

    /// Whether the overlay takes the mouse, and whether Loupe holds Space. Clicks pass through
    /// while a note window is open (so they reach it) and while a menu is open (so the menu
    /// keeps working); Space adds notes only in the second case.
    ///
    /// The one exception is ⌘ or ⇧ held while a new note is being written: then clicks add
    /// elements to the note, and the keyboard stays in it.
    private func applyMouseHandling() {
        window?.ignoresMouseEvents = !isInspectionActive || menuSurface != nil || (isPopoverActive && !isPicking)
        menuNoteKey.setRegistered(isInspectionActive && !isNoteShowing && menuSurface != nil && isPointerOverMenu)
        stopKey.setRegistered(Self.holdsEscape(
            isInspecting: isInspectionActive,
            isNoteOpen: isPopoverActive,
            isMenuOpen: menuSurface != nil,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            inspectedPID: targetApp.id,
            loupePID: ProcessInfo.processInfo.processIdentifier,
            isLoupeBusy: isLoupeBusy
        ))
    }

    /// One of Loupe's own popovers, windows or menus has the keyboard: the app picker,
    /// Settings, setup, or the toolbar's right-click menu
    private var isLoupeBusy: Bool {
        if isTrackingOwnMenu { return true }
        guard let key = NSApp.keyWindow else { return false }
        return key !== window && !exclusionWindows.contains(key)
    }

    /// Whether Escape should stop inspecting right now. Only while the inspected app or Loupe
    /// is in front, so Escape keeps working in other apps. An open menu or note window closes
    /// with Escape itself, and so do Loupe's own popovers and menus, so Loupe lets go of it then.
    nonisolated static func holdsEscape(
        isInspecting: Bool,
        isNoteOpen: Bool,
        isMenuOpen: Bool,
        frontmostPID: pid_t?,
        inspectedPID: pid_t,
        loupePID: pid_t,
        isLoupeBusy: Bool
    ) -> Bool {
        guard isInspecting, !isNoteOpen, !isMenuOpen, let frontmostPID else { return false }
        if frontmostPID == inspectedPID { return true }
        return frontmostPID == loupePID && !isLoupeBusy
    }

    private func startSurfaceTracking() {
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMenuSurface() }
        }
        RunLoop.main.add(timer, forMode: .common)
        surfaceTimer = timer
    }

    /// See whether the app opened or closed a menu, and follow it
    private func checkMenuSurface() {
        appIsMenuBarOnly = targetApp.isMenuBarOnlyNow
        menuBarStrips = MenuBarGeometry.currentStrips()
        // Loupe isn't told about ⌘ and ⇧ while another app has the keyboard
        addKeyMayHaveChanged()
        let surface = isInspectionActive
            ? MenuSurfaceFinder.current(pid: targetApp.id, isMenuBarOnly: appIsMenuBarOnly, menuBarStrips: menuBarStrips)
            : nil
        if surface != menuSurface {
            // A submenu opening or closing only changes the frame, which the next display
            // frame picks up; a menu opening or closing changes how the overlay behaves
            let modeChanged = (surface == nil) != (menuSurface == nil)
            menuSurface = surface
            findNotesInOpenMenu()
            if modeChanged { menuModeDidChange() }
        } else if menuSurface != nil, window?.isVisible == false {
            // Hidden when another app came forward, but the menu is still open
            window?.orderFrontRegardless()
        }
        updateMenuBarBadges()
        updateTrackingSpeed()
        followTarget()
    }

    /// Move the overlay onto an open menu, or back to the app's window when it closes
    private func menuModeDidChange() {
        clearHighlight()
        cancelSelecting()
        setHoveredBadge(nil)
        lastPointerLocation = nil
        isPointerOverMenu = false
        applyMouseHandling()

        // Just above an open menu, so the highlight shows on top of it; the label one higher
        let level = menuSurface.map { NSWindow.Level(rawValue: max($0.layer, NSWindow.Level.floating.rawValue) + 1) } ?? .floating
        window?.level = level
        elementLabelController.level = NSWindow.Level(rawValue: level.rawValue + 1)
        // Back over the window at once when a menu closes; the next read corrects it if it moved
        if menuSurface == nil, !appIsMenuBarOnly, let appWindowFrame { place(over: appWindowFrame) }
        followTarget()
        if menuSurface != nil {
            window?.orderFrontRegardless()
        } else if isAnotherAppInFront {
            // The menu closed because the person went to another app, or they opened it from
            // there. Left on screen, the overlay would take clicks meant for that app.
            window?.orderOut(nil)
        }
        updateMenuBarBadges(redraw: true)
    }

    /// The person is using an app other than the inspected one or Loupe
    private var isAnotherAppInFront: Bool {
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        return front != targetApp.id && front != ProcessInfo.processInfo.processIdentifier
    }

    /// Show how many notes are inside each of the app's menu bar icons. Only while its menus
    /// are closed: an open menu shows each note on its item instead.
    /// - Parameter redraw: Recount from the icons already read, for when notes or the menu changed
    private func updateMenuBarBadges(redraw: Bool = false) {
        guard isInspectionActive, menuSurface == nil, annotationStore.annotations.contains(where: isInDropdown) else {
            menuBarBadges.hide()
            return
        }
        if redraw { showMenuBarCounts() }

        // Icons rarely move, so they're read again once a second at most
        guard !isReadingMenuBarIcons,
              Date().timeIntervalSince(lastMenuBarIconRead) >= 1,
              let app = inspector.quickTargetAppElement else { return }
        lastMenuBarIconRead = Date()
        isReadingMenuBarIcons = true
        let element = UncheckedElement(element: app)
        // Read the icons off the main thread, so an app paused in the debugger can't stall Loupe
        Task.detached(priority: .utility) { [weak self] in
            let icons = MenuBarNoteGrouping.icons(of: element.element)
            await MainActor.run {
                guard let self else { return }
                self.isReadingMenuBarIcons = false
                self.menuBarIcons = icons
                if self.isInspectionActive, self.menuSurface == nil {
                    self.showMenuBarCounts()
                } else {
                    self.menuBarBadges.hide()
                }
            }
        }
    }

    /// Draw the counts on the menu bar icons last read
    private func showMenuBarCounts() {
        let notes = annotationStore.annotations.filter(isInDropdown)
        let counts = MenuBarNoteGrouping.counts(for: notes, icons: menuBarIcons, appIsMenuBarOnly: appIsMenuBarOnly)
        menuBarBadges.show(counts.keys.sorted().map { index in
            let count = counts[index]!
            return MenuBarNoteBadgesController.Badge(
                iconFrame: menuBarIcons[index].frame,
                count: count.open > 0 ? count.open : count.total,
                allFinished: count.open == 0
            )
        })
    }

    /// Where to open a note whose badge isn't on screen: its menu bar icon when its menu is
    /// closed, else where its element was when the note was made. AX coordinates.
    private func frameForNoteWithoutBadge(_ note: Annotation) -> CGRect {
        guard menuSurface == nil, isInDropdown(note) else { return note.elementFrame }
        if let index = MenuBarNoteGrouping.iconIndex(for: note, icons: menuBarIcons, appIsMenuBarOnly: appIsMenuBarOnly) {
            return menuBarIcons[index].frame
        }
        return note.elementFrame
    }

    /// Whether a note is inside one of the app's menus or menu bar panels
    private func isInDropdown(_ note: Annotation) -> Bool {
        MenuBarNoteGrouping.isInDropdown(note, appIsMenuBarOnly: appIsMenuBarOnly, menuBarStrips: menuBarStrips)
    }

    /// Work out which notes belong to the menu that's open: their element has to be at their
    /// spot now. Runs when a menu or submenu opens and when notes change, not every frame.
    private func findNotesInOpenMenu() {
        menuNotesCheck += 1
        guard let surface = menuSurface, let app = inspector.quickTargetAppElement.map(UncheckedElement.init) else {
            notesInOpenMenu = []
            return
        }
        let candidates = annotationStore.annotations.filter(isInDropdown).compactMap { note in
            // Menu notes stay where they were made
            let frame = noteLocator?.frame(for: note, currentWindowFrame: nil) ?? note.elementFrame
            return surface.frame.intersects(frame) ? (id: note.id, fingerprint: ElementFingerprint(annotation: note), frame: frame) : nil
        }
        guard !candidates.isEmpty else {
            notesInOpenMenu = []
            return
        }
        let check = menuNotesCheck
        Task { [weak self] in
            let showing = await AXWork.run {
                Set(candidates.filter { ElementSearch.isShowing($0.fingerprint, at: $0.frame, in: app.element) }.map(\.id))
            }
            // Another menu may have opened in the meantime, with its own check
            guard let self, !self.isClosed, self.menuNotesCheck == check else { return }
            self.notesInOpenMenu = showing
            self.updateAnnotationBadges()
        }
    }

    /// Add a note to whatever is under the pointer, or open the note whose badge is there.
    /// This is what Space does in a menu, where a click would choose the item. Beeps when
    /// nothing of the inspected app is under the pointer.
    private func captureUnderPointer() {
        if popoverController.isSetAside {
            returnToNote()
            return
        }
        guard isInspectionActive, !isPopoverActive, window?.isVisible == true else {
            NSSound.beep()
            return
        }
        // Read what's under the pointer now, not at the last mouse move
        guard let point = updateHover(at: NSEvent.mouseLocation) else {
            clearHighlight()
            guard let badge = overlayState.hoveredBadge else {
                NSSound.beep()
                return
            }
            NSApp.activate()
            DispatchQueue.main.async { [weak self] in
                self?.openNote(id: badge.id, areaAX: badge.areaAX)
            }
            return
        }
        Task { [weak self, inspector] in
            // Everything the note keeps is read before Loupe comes forward, since the menu closes then
            guard let element = await inspector.readElement(at: point).element else {
                NSSound.beep()
                return
            }
            let picked = PickedElement(element)
            let details = await inspector.readDetails(of: [picked])
            NSApp.activate()
            DispatchQueue.main.async {
                guard let self, !self.isPopoverActive else { return }
                self.startOver()
                self.selection.add([picked], details: details)
                self.openNewNote(canPickMore: false)
            }
        }
    }

    // MARK: - Lifecycle

    public override func close() {
        // What the person was writing is there when they come back to the app
        keepDraft()
        // Reads still waiting on the app are ignored from here on
        isClosed = true

        // Remove click monitor before closing
        removeClickMonitor()
        cancelSelecting()
        stopComingBack()

        // Take any open note window down too. Its buttons work through this controller,
        // so left behind (when the inspected app quits or relaunches) it would stay on
        // screen with stale contents and ignore Close.
        notesSubscription = nil
        popoverController.dismiss(animated: false)

        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
        displayLinkContext = nil

        // Stop watching for menus, and take the menu bar counts down
        surfaceTimer?.invalidate()
        surfaceTimer = nil
        menuBarBadges.hide()
        menuNoteKey.unregister()
        stopKey.unregister()
        ownWindowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        ownWindowObservers.removeAll()

        // Hide element label
        elementLabelController.hide()

        // Remove workspace observers
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        super.close()
    }
}

// MARK: - Overlay SwiftUI View

struct OverlayView: View {
    let overlayState: OverlayState
    let onMouseMoved: (NSPoint) -> Void
    /// Given the note's id
    let onBadgeOpen: (UUID) -> Void
    let onEscape: () -> Void

    private let badgeSize = AnnotationBadge.size
    private let badgeColor = Color.loupeBadge
    private let doneColor = Color.green
    private let dismissedColor = Color.gray

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Transparent background that captures events
                Color.clear
                    .contentShape(Rectangle())

                // Highlight and badges drawing
                Canvas { context, size in
                    if let box = overlayState.selectionBox {
                        drawHighlight(around: box, fill: overlayState.litElements.isEmpty ? 0.08 : 0.03, context: context)
                    }
                    for element in overlayState.litElements {
                        drawLitElement(element, context: context)
                    }

                    // The same box a click would leave around it
                    if let frame = overlayState.highlightFrame,
                       let box = OverlayWindowController.selectionBox(around: [frame], in: size) {
                        drawHighlight(around: box, context: context)
                    }

                    if let box = overlayState.draggedBox {
                        let path = Path(roundedRect: box, cornerRadius: 3)
                        context.fill(path, with: .color(Color.loupeHighlight.opacity(0.06)))
                        context.stroke(path, with: .color(Color.loupeHighlight), lineWidth: 1)
                    }

                    // Draw annotation badges
                    for badge in overlayState.annotationBadges {
                        drawBadge(context: context, badge: badge, isHovered: overlayState.hoveredBadgeID == badge.id)
                    }
                }

                // Overlay SwiftUI buttons for hovered badge tooltips
                // This provides proper tooltip and click handling that Canvas can't do
                if let badge = overlayState.hoveredBadge {
                    BadgeButton(badge: badge, elements: overlayState.selectedFrames, viewSize: geometry.size) {
                        onBadgeOpen(badge.id)
                    }
                    .position(badge.position)
                    // The tooltip fades in again for each badge
                    .id(badge.id)
                }
            }
            .background(MouseTrackingView(onMouseMoved: onMouseMoved, onEscape: onEscape))
        }
    }

    /// The coral outline around an element
    private func drawHighlight(around rect: CGRect, fill: Double = 0.08, context: GraphicsContext) {
        let path = Path(roundedRect: rect, cornerRadius: 6)

        // Draw outer glow (multiple strokes with increasing blur/opacity)
        context.stroke(
            path,
            with: .color(Color.loupeHighlight.opacity(0.3)),
            style: StrokeStyle(lineWidth: 8)
        )

        context.stroke(
            path,
            with: .color(Color.loupeHighlight.opacity(0.5)),
            style: StrokeStyle(lineWidth: 5)
        )

        // Draw solid coral border
        context.stroke(
            path,
            with: .color(Color.loupeHighlight),
            style: StrokeStyle(lineWidth: 2)
        )

        // Draw subtle fill
        context.fill(
            path,
            with: .color(Color.loupeHighlight.opacity(fill))
        )
    }

    /// One of several elements in a box. Lighter than the box, so the box reads as one selection.
    private func drawLitElement(_ element: LitElement, context: GraphicsContext) {
        var context = context
        if element.emphasis == .faded { context.opacity = 0.35 }
        // Rows touch each other, so their outlines go inside to keep from doubling up
        let inset = element.isStacked ? min(4, element.frame.height / 8) : 0
        let path = Path(roundedRect: element.frame.insetBy(dx: 0, dy: inset), cornerRadius: 5)
        context.fill(path, with: .color(Color.loupeHighlight.opacity(element.emphasis == .pointedAt ? 0.3 : 0.14)))
        context.stroke(path, with: .color(Color.loupeHighlight.opacity(0.8)), lineWidth: element.emphasis == .pointedAt ? 2 : 1)
    }

    private func color(for status: NoteStatus) -> Color {
        switch status {
        case .pending, .seen: return badgeColor
        case .done: return doneColor
        case .dismissed: return dismissedColor
        }
    }

    private func drawBadge(context: GraphicsContext, badge: AnnotationBadge, isHovered: Bool) {
        // A badge is faded while none of what its note is about can be found
        var context = context
        if badge.isMissing {
            context.opacity = isHovered ? 0.8 : 0.5
        }

        let badgeRect = CGRect(
            x: badge.position.x - badgeSize / 2,
            y: badge.position.y - badgeSize / 2,
            width: badgeSize,
            height: badgeSize
        )

        // Circle color shows the note's status
        let circlePath = Path(ellipseIn: badgeRect)
        context.fill(circlePath, with: .color(color(for: badge.status)))

        // White border for visibility, thicker when hovered
        context.stroke(circlePath, with: .color(.white), lineWidth: isHovered ? 3 : 2)

        if badge.status == .done {
            // Checkmark for finished notes
            let center = badge.position
            var checkPath = Path()
            checkPath.move(to: CGPoint(x: center.x - 4, y: center.y))
            checkPath.addLine(to: CGPoint(x: center.x - 1, y: center.y + 3))
            checkPath.addLine(to: CGPoint(x: center.x + 4, y: center.y - 3))
            context.stroke(checkPath, with: .color(.white), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        } else {
            // Draw number text
            let numberText = Text("\(badge.number)")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.white)

            context.draw(
                context.resolve(numberText),
                at: badge.position,
                anchor: .center
            )
        }
    }
}

// MARK: - Badge Button (for hover tooltip and click handling)

private struct BadgeButton: View {
    let badge: AnnotationBadge
    /// What its note is about, in overlay-local coordinates
    let elements: [CGRect]
    let viewSize: CGSize
    let onOpen: () -> Void

    @State private var isShowingTooltip = false

    var body: some View {
        Button(action: onOpen) {
            Color.clear
                .frame(width: AnnotationBadge.size + 4, height: AnnotationBadge.size + 4)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // The button is only here while the pointer is on the badge, so there's nothing to wait
        // for. `onHover` can miss a pointer that was there first, and the tooltip never showed.
        .onAppear {
            withAnimation(.easeOut(duration: 0.18)) { isShowingTooltip = true }
        }
        .overlay {
            if isShowingTooltip {
                TooltipLayout(badge: badge.position, elements: elements, overlay: viewSize) {
                    BadgeTooltipView(badge: badge)
                }
            }
        }
    }
}

// MARK: - Badge Tooltip View

/// Puts a badge's tooltip near it, where all of it shows (nothing does past the overlay's edges)
/// and it covers as little as possible of what the note is about. Goes centered over the badge.
struct TooltipLayout: Layout {
    static let widths: ClosedRange<CGFloat> = 160...280

    let badge: CGPoint
    /// What its note is about
    let elements: [CGRect]
    let overlay: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        // Glass isn't drawn in a container without a size of its own
        subviews.first.map { frame(for: $0).size } ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        guard let tooltip = subviews.first else { return }
        let frame = frame(for: tooltip)
        tooltip.place(
            at: CGPoint(x: bounds.midX + frame.minX - badge.x, y: bounds.midY + frame.minY - badge.y),
            proposal: ProposedViewSize(frame.size)
        )
    }

    private func frame(for tooltip: LayoutSubview) -> CGRect {
        frame(idealWidth: tooltip.sizeThatFits(.unspecified).width) { width in
            tooltip.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
    }

    /// Where the tooltip goes, in overlay-local coordinates
    /// - Parameters:
    ///   - idealWidth: What it would take on one line
    ///   - height: How tall it is at a given width
    func frame(idealWidth: CGFloat, height: (CGFloat) -> CGFloat) -> CGRect {
        let room = CGRect(origin: .zero, size: overlay).insetBy(dx: 8, dy: 8)
        let mark = CGRect(origin: badge, size: .zero).insetBy(dx: -12, dy: -12)
        let ideal = min(max(idealWidth, Self.widths.lowerBound), Self.widths.upperBound)

        func option(width: CGFloat, _ origin: (CGSize) -> CGPoint) -> CGRect {
            let size = CGSize(width: width, height: height(width))
            let origin = origin(size)
            return CGRect(
                x: max(room.minX, min(origin.x, room.maxX - size.width)),
                y: max(room.minY, min(origin.y, room.maxY - size.height)),
                width: size.width, height: size.height
            )
        }

        // Beside the badge: on the right when it fits there, otherwise first where there's more room
        let gap: CGFloat = 6
        let left = mark.minX - gap - room.minX
        let right = room.maxX - mark.maxX - gap
        var options: [CGRect] = []
        for isRight in right >= min(ideal, left) ? [true, false] : [false, true] {
            let width = min(ideal, isRight ? right : left)
            guard width >= Self.widths.lowerBound else { continue }
            options.append(option(width: width) {
                CGPoint(x: isRight ? mark.maxX + gap : mark.minX - gap - $0.width, y: badge.y - $0.height / 2)
            })
        }
        // Under or over the element it's on, which is the one whose top-right corner is nearest
        func distance(_ element: CGRect) -> CGFloat { hypot(element.maxX - badge.x, element.minY - badge.y) }
        let element = elements.min { distance($0) < distance($1) } ?? mark
        let width = min(ideal, room.width)
        options.append(option(width: width) { CGPoint(x: badge.x - $0.width / 2, y: element.maxY + gap) })
        options.append(option(width: width) { CGPoint(x: badge.x - $0.width / 2, y: element.minY - gap - $0.height) })

        func covered(by frame: CGRect) -> CGFloat {
            elements.reduce(0) { area, element in
                let part = frame.intersection(element)
                return part.isNull ? area : area + part.width * part.height
            }
        }
        // Never over the badge itself. Then the first of those that cover the least of the elements.
        let clear = options.filter { !$0.intersects(mark) }
        return (clear.isEmpty ? options : clear).min { covered(by: $0) < covered(by: $1) }!
    }
}

private struct BadgeTooltipView: View {
    let badge: AnnotationBadge

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Element name (same as the hover label during inspection)
            Text(badge.elementName)
                .fontWeight(.semibold)
                .foregroundStyle(.primary)

            // Feedback text — what the user said should change
            if !badge.text.isEmpty {
                Divider()
                    .opacity(0.3)

                Text(badge.text)
                    .foregroundStyle(.primary)
                    .italic()
                    .lineLimit(4)
            }

            if let missingNotice = badge.missingNotice {
                Label(missingNotice, systemImage: "eye.slash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }

            // Status and open hint
            Text("\(badge.statusLabel). \(badge.openHint)")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
        }
        .font(.system(size: 13))
        .padding(12)
        .frame(maxWidth: TooltipLayout.widths.upperBound, alignment: .leading)
        .loupeGlassBackground(cornerRadius: 12)
        .allowsHitTesting(false) // Don't block clicks on the badge
    }
}

// MARK: - Mouse Tracking NSView

struct MouseTrackingView: NSViewRepresentable {
    let onMouseMoved: (NSPoint) -> Void
    let onEscape: () -> Void

    func makeNSView(context: Context) -> MouseTrackingNSView {
        let view = MouseTrackingNSView()
        view.onMouseMoved = onMouseMoved
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ nsView: MouseTrackingNSView, context: Context) {
        nsView.onMouseMoved = onMouseMoved
        nsView.onEscape = onEscape
    }
}

class MouseTrackingNSView: NSView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onEscape: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let existing = trackingArea {
            removeTrackingArea(existing)
        }

        let options: NSTrackingArea.Options = [
            .mouseMoved,
            .activeAlways,
            .inVisibleRect
        ]

        trackingArea = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )

        addTrackingArea(trackingArea!)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func mouseMoved(with event: NSEvent) {
        // Use NSEvent.mouseLocation for reliable screen coordinates
        // This bypasses coordinate confusion from the NSHostingView hierarchy
        let screenLocation = NSEvent.mouseLocation
        onMouseMoved?(screenLocation)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape key
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }
}

// MARK: - CVDisplayLink Context

/// Context object to safely pass OverlayWindowController reference to CVDisplayLink callback
private final class DisplayLinkContext {
    weak var controller: OverlayWindowController?

    init(controller: OverlayWindowController) {
        self.controller = controller
    }
}

// MARK: - Window Owner

/// The app that owns an on-screen window, used to decide whether the target app is covered
struct WindowOwner: Equatable {
    let pid: pid_t
    let name: String
}

// MARK: - Lit Element

/// One of several elements in a box, in overlay-local coordinates
struct LitElement: Equatable {
    enum Emphasis {
        case normal
        /// The pointer is over its name in the note window
        case pointedAt
        /// The pointer is over another one's name
        case faded
    }

    let frame: CGRect
    let isStacked: Bool
    let emphasis: Emphasis
}

// MARK: - Annotation Badge

/// A note's number, in overlay-local coordinates
struct AnnotationBadge: Equatable, Identifiable {
    /// Something the note is about
    struct Element: Equatable {
        /// A note's first element goes by the note's id
        let id: UUID
        /// Where it is now, adjusted for window movement (AX coordinates)
        let frameAX: CGRect
        /// Loupe can't find it anymore, so this is where it was last seen
        let isMissing: Bool
        let isStacked: Bool
    }

    /// The note's id
    let id: UUID
    let number: Int
    var position: CGPoint
    let text: String
    let elementName: String
    let status: NoteStatus
    /// What the note needs, worded like the note window's label ("Question for you", "Done")
    let statusLabel: String
    let elements: [Element]
    /// What to say about elements Loupe can't find, if there are any
    let missingNotice: String?
    /// How to open the note: a click, or in a menu (where a click chooses the item) the spacebar
    let openHint: String

    static let size: CGFloat = 20

    /// Loupe can't find any of what the note is about, so the badge marks where it was last seen
    var isMissing: Bool { elements.allSatisfy(\.isMissing) }

    /// Around everything the note is about, as far as Loupe can find it (AX coordinates)
    var areaAX: CGRect { Self.located(elements).map(\.frameAX).reduce(.null) { $0.union($1) } }

    /// The elements Loupe can find, or all of them, where they were last seen, when it can't find any
    static func located(_ elements: [Element]) -> [Element] {
        let found = elements.filter { !$0.isMissing }
        return found.isEmpty ? elements : found
    }

    /// The hit test rect for this badge (used for hover detection)
    var hitTestRect: CGRect {
        CGRect(x: position.x - Self.size / 2, y: position.y - Self.size / 2, width: Self.size, height: Self.size)
    }
}
