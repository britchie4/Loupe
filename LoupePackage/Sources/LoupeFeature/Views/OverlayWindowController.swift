import AppKit
import SwiftUI
import CoreVideo
import CoreGraphics
import Combine

// MARK: - Custom Window for Click Support

/// Custom NSWindow subclass that can become key even when borderless.
/// Required for transparent overlay windows to receive mouse click events.
private class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Observable State for SwiftUI Canvas

/// Observable state class that allows SwiftUI Canvas to automatically redraw when highlightFrame changes.
/// This bridges AppKit's mouse tracking events with SwiftUI's reactive rendering system.
@Observable
class OverlayState {
    var highlightFrame: CGRect?
    /// The index of the badge currently being hovered (nil if none)
    var hoveredBadgeIndex: Int?
    /// Annotation badges to render (observable so Canvas redraws when they change)
    var annotationBadges: [AnnotationBadge] = []

    // MARK: - Region Selection State

    /// Whether the user is currently drawing a selection region (Shift+Drag)
    var isDrawingRegion: Bool = false
    /// The starting point of the region selection (in local coordinates)
    var regionStartPoint: CGPoint?
    /// The current selection region rectangle (in local coordinates)
    var currentRegionRect: CGRect?
    /// Elements currently within the selection region
    var selectedElements: [AXElementInfo] = []
}

/// Controller for the transparent overlay window that draws element highlights
@MainActor
public final class OverlayWindowController: NSWindowController {

    private let inspector: AccessibilityInspector
    private let targetApp: TargetApp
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
    /// and the overlay window ignores mouse events so clicks reach the popover
    private var isPopoverActive = false {
        didSet {
            guard isPopoverActive != oldValue else { return }
            // When popover is active, let mouse events pass through the overlay
            // to reach the PopoverPanel
            applyMouseHandling()
        }
    }

    /// Called when a note's window opens, with the note's id
    public var onNoteOpened: ((UUID) -> Void)?

    /// The note whose window is open, if any
    public var openNoteID: UUID? { popoverController.openNoteID }

    /// Open a note's window from outside the overlay, for example from a notification.
    /// Does nothing while another note window is open.
    public func showNote(id: UUID) {
        Task { [weak self] in
            guard let self else { return }
            // Place the overlay first, so the note opens where its element is now
            if self.menuSurface == nil, !self.appIsMenuBarOnly {
                self.didReadWindowFrame(await self.inspector.readTargetWindowFrame())
            }
            // As inspecting starts, the menu bar icons haven't been read yet
            if self.menuBarIcons.isEmpty, let note = self.annotationStore.note(id: id), self.isInDropdown(note),
               let app = self.inspector.quickTargetAppElement.map(UncheckedElement.init) {
                self.menuBarIcons = await AXWork.run { MenuBarNoteGrouping.icons(of: app.element) }
            }
            guard !self.isClosed else { return }
            self.openNote(id: id)
        }
    }

    /// Callback triggered when user presses Escape to collapse the toolbar
    /// This allows the coordinator to handle the collapse and cleanup properly
    public var onRequestCollapse: (() -> Void)?

    /// Windows whose frames should be excluded from mouse event processing.
    /// Mouse moves and clicks within these windows will be passed through.
    private var exclusionWindows: [NSWindow] = []

    /// Guards against double-processing when click handling is deferred
    private var isPendingPopoverClick = false

    /// What the note being written keeps about its element, once it has been read
    private var newNoteContext: (elementID: UUID, context: AccessibilityInspector.NoteContext)?

    /// Container view that wraps NSHostingView (unflipped, for correct popover positioning)
    private var containerView: NSView?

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
            self?.onRequestCollapse?()
        }
        menuNoteKey.onPress = { [weak self] in
            self?.captureUnderPointer()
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
            onMouseClicked: { [weak self] in self?.handleMouseClicked() },
            onBadgeOpen: { [weak self] badgeId in self?.openNote(id: badgeId) },
            onEscape: { [weak self] in self?.onRequestCollapse?() }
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
            isMouseButtonDown: NSEvent.pressedMouseButtons != 0,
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
        let workspace = NSWorkspace.shared
        let center = workspace.notificationCenter
        let targetPid = targetApp.id

        // Get Loupe's own process identifier to ignore self-activation
        let loupePid = ProcessInfo.processInfo.processIdentifier

        // Monitor when any app becomes active to show/hide overlay appropriately
        let activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }

            // Escape belongs to Loupe only while the inspected app or Loupe is in front
            Task { @MainActor in self?.applyMouseHandling() }

            if app.processIdentifier == targetPid {
                // Target app became active - show overlay
                Task { @MainActor in
                    self?.window?.orderFront(nil)
                    self?.followTarget()
                }
            } else if app.processIdentifier == loupePid {
                // Loupe itself became active - clear highlights but keep overlay window visible
                // This prevents highlighting Loupe's own UI elements while allowing
                // users to interact with Loupe's main window
                Task { @MainActor in
                    self?.clearHighlight()
                }
            } else {
                // Some other app (not target, not Loupe) became active - hide everything
                Task { @MainActor in
                    self?.clearHighlight()
                    self?.popoverController.dismiss(animated: false)
                    self?.window?.orderOut(nil)
                }
            }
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

    /// Keep the overlay over an open menu or dropdown, else over the app's window. The window's
    /// frame is read off the main thread, one read at a time, so an app that isn't answering
    /// leaves the overlay where it was rather than freezing Loupe.
    private func followTarget() {
        guard !isClosed else { return }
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
        guard !isClosed, let frame else { return }
        if appWindowFrame != frame {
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
        let placed: [(annotation: Annotation, elementFrame: CGRect, corner: CGPoint)] = annotationStore.annotations.compactMap { annotation in
            guard isInDropdown(annotation) == (surface != nil) else {
                return nil
            }
            // Where the element is now (it may have moved since the note was made), else where it was
            let elementFrame = noteLocator?.frame(for: annotation, currentWindowFrame: currentWindowFrame)
                ?? annotation.elementFrame(currentWindowFrame: currentWindowFrame)
            // Only notes on the menu that's open, not another one that happens to be closed
            if surface != nil, !notesInOpenMenu.contains(annotation.id) { return nil }
            guard let localFrame = convertAXFrameToLocal(elementFrame) else { return nil }

            // Each badge starts at the top-right corner of its element
            return (annotation, elementFrame, CGPoint(x: localFrame.maxX - 10, y: localFrame.minY + 10))
        }
        // Notes on the same element would all land on that one corner, hiding all but one
        let positions = Self.spreadBadgePositions(placed.map(\.corner))

        let badges = zip(placed, positions).map { item, badgePosition in
            let (annotation, elementFrame, _) = item
            return AnnotationBadge(
                id: annotation.id,
                number: annotation.badgeNumber,
                position: badgePosition,
                text: annotation.text,
                elementName: annotation.displayLabel(style: settings.namingStyle),
                status: annotation.status,
                statusLabel: NoteAttention(note: annotation).label,
                elementFrameAX: elementFrame,
                isElementMissing: noteLocator?.isMissing(annotation.id) ?? false,
                openHint: surface != nil ? Self.menuOpenHint : Self.clickToOpenHint
            )
        }
        // Runs several times a second, so redraw only when a badge actually changed
        if badges != overlayState.annotationBadges { overlayState.annotationBadges = badges }
        // Keep an open note window's "can't find this element" line in step with its badge
        popoverController.elementsMissingDidChange(Set(badges.filter(\.isElementMissing).map(\.id)))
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
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self = self,
                  let window = self.window,
                  self.isInspectionActive else {
                return event
            }

            // When popover is active, don't consume clicks - let them reach the popover panel
            // (The popover's own click monitor handles click-outside behavior)
            guard !self.isPopoverActive else {
                return event
            }

            // Pass through clicks in exclusion zones (e.g., toolbar)
            let mouseLocation = NSEvent.mouseLocation
            if self.isLocationInExclusionZone(mouseLocation) {
                return event
            }

            // Check if click is within our window using mouse location in screen coordinates
            if window.frame.contains(mouseLocation) {
                // Only capture click if target app's window is frontmost at this position
                // Otherwise, pass through so user can interact with the window in front
                if self.isTargetAppWindowFrontmostAt(mouseLocation) {
                    guard !self.isPendingPopoverClick else { return event }
                    self.isPendingPopoverClick = true

                    // IMPORTANT: Do NOT consume the click (return nil). On macOS 14+,
                    // NSApp.activate() only succeeds when macOS registers recent user
                    // interaction with the app's windows. If we consume the click, it
                    // never reaches the window and activation is silently declined.
                    // Instead, let the click through and defer handling to the next
                    // run loop cycle, by which time the app should be active.
                    NSApp.activate()

                    DispatchQueue.main.async {
                        self.isPendingPopoverClick = false
                        self.handleMouseClicked(event: event)
                    }
                    return event  // Let click reach the window for activation
                }
            }
            return event  // Pass through clicks outside our window or when another window is in front
        }
    }

    /// Remove the click event monitor when inspection mode is deactivated
    private func removeClickMonitor() {
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
    }

    private func handleMouseMoved(_ screenLocation: NSPoint) {
        // Block hover highlighting while popover is active (modal state)
        guard !isPopoverActive else { return }

        if let point = updateHover(at: screenLocation) {
            isPointerOverApp = true
            readElement(at: point)
        } else {
            clearHighlight()
        }
    }

    /// Work out what the pointer is over, without asking the inspected app anything, and note
    /// the badge under it if there is one
    /// - Returns: Where to read the app's element (AX coordinates), or nil when the pointer is
    ///   over a badge, Loupe's toolbar, another app or nothing
    private func updateHover(at screenLocation: NSPoint) -> CGPoint? {
        overlayState.hoveredBadgeIndex = nil

        // Not over an exclusion zone (e.g., toolbar)
        guard !isLocationInExclusionZone(screenLocation) else { return nil }

        // screenLocation is already in screen coordinates (bottom-left origin)
        // from NSEvent.mouseLocation - no window conversion needed

        // Only within our overlay window (which is sized to match the target app's window),
        // and only where no other app's window is covering it
        guard let window, window.frame.contains(screenLocation),
              isTargetAppWindowFrontmostAt(screenLocation) else { return nil }

        // Check if hovering over any badge
        if let localPoint = convertScreenToLocal(screenLocation),
           // Later badges are drawn on top, so where two overlap the top one wins
           let index = overlayState.annotationBadges.lastIndex(where: { $0.hitTestRect.contains(localPoint) }) {
            overlayState.hoveredBadgeIndex = index
            return nil
        }

        // Convert to AX coordinate system (flip Y using primary screen height)
        let primaryHeight = NSScreen.primaryScreenHeight
        guard primaryHeight > 0 else { return nil }
        return CGPoint(x: screenLocation.x, y: primaryHeight - screenLocation.y)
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
        // The pointer may have left the app, or a note window opened, while it was being read
        guard !isClosed, isPointerOverApp, !isPopoverActive else { return }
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
                // In a menu a click chooses the item, so say how to add a note instead
                hint: menuSurface != nil ? Self.menuNoteHint : nil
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
        overlayState.hoveredBadgeIndex = nil
    }

    /// Open a saved note to edit it, read replies, or delete it
    /// - Parameter elementFrameAX: Where to open it, when the caller knows where the badge was
    ///   (a menu can close between pressing Space on a badge and the window opening)
    private func openNote(id: UUID, elementFrameAX: CGRect? = nil) {
        guard !isPopoverActive,
              let note = annotationStore.annotations.first(where: { $0.id == id }) else {
            return
        }
        // A note inside a closed menu has no badge on screen: open it at its menu bar icon
        let badge = overlayState.annotationBadges.first(where: { $0.id == id })
        guard let elementScreenFrame = convertAXFrameToScreen(elementFrameAX ?? badge?.elementFrameAX ?? frameForNoteWithoutBadge(note)) else {
            return
        }

        overlayState.hoveredBadgeIndex = nil
        isPopoverActive = true

        popoverController.showNote(
            note,
            forElementFrame: elementScreenFrame,
            preferredEdge: preferredPopoverEdge(for: elementScreenFrame),
            summary: NoteElementSummary(annotation: note),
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
                self?.isPopoverActive = false
            }
        )
        popoverController.elementsMissingDidChange(badge?.isElementMissing == true ? [id] : [])
        onNoteOpened?(id)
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

    private func handleMouseClicked(event: NSEvent? = nil) {
        // Block new clicks while popover is active (modal state)
        // The popover's click monitor handles clicks and shows wiggle animation
        guard !isPopoverActive else { return }

        // If hovering over a badge, open that note instead of creating a new one
        if let hoveredIndex = overlayState.hoveredBadgeIndex {
            let badge = overlayState.annotationBadges[hoveredIndex]
            openNote(id: badge.id)
            return
        }

        // Usually the highlighted element is the one clicked
        if !isReadingElement {
            guard let element = inspector.currentElement else { return }
            showNewNote(for: element)
            return
        }
        // The pointer only just got here and the highlight hasn't caught up, so read this spot
        guard let point = updateHover(at: NSEvent.mouseLocation) else { return }
        Task { [weak self, inspector] in
            guard let element = await inspector.readElement(at: point).element else { return }
            self?.showHighlight(for: element)
            self?.showNewNote(for: element)
        }
    }

    /// Open the window for writing a new note on an element
    /// - Parameter context: What the note keeps about the element, if it has been read already.
    ///   Otherwise it's read while the person writes.
    private func showNewNote(for element: AXElementInfo, context: AccessibilityInspector.NoteContext? = nil) {
        guard !isClosed, !isPopoverActive, let elementScreenFrame = convertAXFrameToScreen(element.frame) else {
            return
        }
        newNoteContext = context.map { (element.id, $0) }
        if context == nil {
            Task { [weak self, inspector] in
                let context = await inspector.readNoteContext(for: element)
                self?.newNoteContext = (element.id, context)
            }
        }

        let preferredEdge = preferredPopoverEdge(for: elementScreenFrame)

        // Enter modal state before showing popover
        isPopoverActive = true

        popoverController.showNewNote(
            forElementFrame: elementScreenFrame,
            preferredEdge: preferredEdge,
            summary: NoteElementSummary(element: element, appName: targetApp.name),
            onAdd: { [weak self] text in
                guard let self = self else { return }
                let context = self.newNoteContext.flatMap { $0.elementID == element.id ? $0.context : nil }
                _ = self.annotationStore.addAnnotation(
                    text: text,
                    for: element,
                    windowTitle: context?.windowTitle ?? element.windowTitle,
                    allAttributes: context?.allAttributes,
                    appName: self.targetApp.name,
                    bundleIdentifier: self.targetApp.bundleIdentifier
                )
                self.updateAnnotationBadges()
            },
            onDismiss: { [weak self] in
                guard let self = self else { return }
                // Exit modal state when popover closes
                self.isPopoverActive = false

                // Don't activate target app here - Loupe should retain focus
                // for the entire inspection session. Focus is only released
                // when the user collapses the toolbar (exits inspection mode).
            }
        )
    }

    // MARK: - Menus and Dropdowns

    /// What the hover label says in a menu, where a click would choose the item
    nonisolated static let menuNoteHint = "Press the spacebar to add a note"
    /// How a badge's note opens: by clicking it, or in a menu by pressing the spacebar over it
    nonisolated static let clickToOpenHint = "Click to open."
    nonisolated static let menuOpenHint = "Press the spacebar to open."

    /// Whether the overlay takes the mouse, and whether Loupe holds Space. Clicks pass through
    /// while a note window is open (so they reach it) and while a menu is open (so the menu
    /// keeps working); Space adds notes only in the second case.
    private func applyMouseHandling() {
        window?.ignoresMouseEvents = !isInspectionActive || isPopoverActive || menuSurface != nil
        menuNoteKey.setRegistered(isInspectionActive && !isPopoverActive && menuSurface != nil && isPointerOverMenu)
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
        overlayState.hoveredBadgeIndex = nil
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
        }
        updateMenuBarBadges(redraw: true)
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
        guard isInspectionActive, !isPopoverActive, window?.isVisible == true else {
            NSSound.beep()
            return
        }
        // Read what's under the pointer now, not at the last mouse move
        guard let point = updateHover(at: NSEvent.mouseLocation) else {
            clearHighlight()
            guard let badge = overlayState.hoveredBadgeIndex.map({ overlayState.annotationBadges[$0] }) else {
                NSSound.beep()
                return
            }
            NSApp.activate()
            DispatchQueue.main.async { [weak self] in
                self?.openNote(id: badge.id, elementFrameAX: badge.elementFrameAX)
            }
            return
        }
        Task { [weak self, inspector] in
            // Everything the note keeps is read before Loupe comes forward, since the menu closes then
            guard let element = await inspector.readElement(at: point).element else {
                NSSound.beep()
                return
            }
            let context = await inspector.readNoteContext(for: element)
            NSApp.activate()
            DispatchQueue.main.async {
                self?.showNewNote(for: element, context: context)
            }
        }
    }

    // MARK: - Lifecycle

    public override func close() {
        // Reads still waiting on the app are ignored from here on
        isClosed = true

        // Remove click monitor before closing
        removeClickMonitor()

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
    let onMouseClicked: () -> Void
    let onBadgeOpen: (UUID) -> Void
    let onEscape: () -> Void

    private let badgeSize: CGFloat = 20
    private let badgeColor = Color.loupeBadge
    private let doneColor = Color.green
    private let dismissedColor = Color.gray

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Transparent background that captures events
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onMouseClicked()
                    }

                // Highlight and badges drawing
                Canvas { context, size in
                    // Draw element highlight
                    if let frame = overlayState.highlightFrame {
                        let rect = CGRect(
                            x: frame.origin.x - 2,
                            y: frame.origin.y - 2,
                            width: frame.width + 4,
                            height: frame.height + 4
                        )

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
                            with: .color(Color.loupeHighlight.opacity(0.08))
                        )
                    }

                    // Draw annotation badges
                    for (index, badge) in overlayState.annotationBadges.enumerated() {
                        let isHovered = overlayState.hoveredBadgeIndex == index
                        drawBadge(context: context, badge: badge, isHovered: isHovered)
                    }
                }

                // Overlay SwiftUI buttons for hovered badge tooltips
                // This provides proper tooltip and click handling that Canvas can't do
                ForEach(Array(overlayState.annotationBadges.enumerated()), id: \.element.id) { index, badge in
                    if overlayState.hoveredBadgeIndex == index {
                        BadgeButton(badge: badge, viewSize: geometry.size) {
                            onBadgeOpen(badge.id)
                        }
                        .position(badge.position)
                    }
                }
            }
            .background(MouseTrackingView(
                onMouseMoved: onMouseMoved,
                onMouseClicked: onMouseClicked,
                onEscape: onEscape
            ))
        }
    }

    private func drawBadge(context: GraphicsContext, badge: AnnotationBadge, isHovered: Bool) {
        // A badge whose element can't be found is faded until the element turns up again
        var context = context
        if badge.isElementMissing {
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
        let fillColor: Color
        switch badge.status {
        case .pending, .seen: fillColor = badgeColor
        case .done: fillColor = doneColor
        case .dismissed: fillColor = dismissedColor
        }
        context.fill(circlePath, with: .color(fillColor))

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
    let viewSize: CGSize
    let onOpen: () -> Void

    @State private var isHovered = false

    /// Determine if tooltip should appear on the left side of the badge
    /// to avoid going off-screen on the right edge
    private var shouldShowTooltipOnLeft: Bool {
        let tooltipMaxWidth: CGFloat = 320
        let tooltipOffset: CGFloat = 30
        let rightEdgeBuffer: CGFloat = 20

        // Check if there's enough space on the right
        let spaceOnRight = viewSize.width - badge.position.x
        return spaceOnRight < (tooltipMaxWidth + tooltipOffset + rightEdgeBuffer)
    }

    var body: some View {
        Button(action: onOpen) {
            Color.clear
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.18)) {
                isHovered = hovering
            }
        }
        .overlay(alignment: shouldShowTooltipOnLeft ? .trailing : .leading) {
            if isHovered {
                BadgeTooltipView(badge: badge)
                    .offset(x: shouldShowTooltipOnLeft ? -30 : 30)
                    .scaleEffect(
                        isHovered ? 1 : 0.95,
                        anchor: shouldShowTooltipOnLeft ? .trailing : .leading
                    )
                    .offset(x: isHovered ? 0 : (shouldShowTooltipOnLeft ? 6 : -6))
                    .opacity(isHovered ? 1 : 0)
            }
        }
    }
}

// MARK: - Badge Tooltip View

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
            }

            if badge.isElementMissing {
                Label("Can't find this element on screen right now", systemImage: "eye.slash")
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
        .frame(minWidth: 160, maxWidth: 280, alignment: .leading)
        .loupeGlassBackground(cornerRadius: 12)
        .allowsHitTesting(false) // Don't block clicks on the badge
    }
}

// MARK: - Mouse Tracking NSView

struct MouseTrackingView: NSViewRepresentable {
    let onMouseMoved: (NSPoint) -> Void
    let onMouseClicked: () -> Void
    let onEscape: () -> Void

    func makeNSView(context: Context) -> MouseTrackingNSView {
        let view = MouseTrackingNSView()
        view.onMouseMoved = onMouseMoved
        view.onMouseClicked = onMouseClicked
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ nsView: MouseTrackingNSView, context: Context) {
        nsView.onMouseMoved = onMouseMoved
        nsView.onMouseClicked = onMouseClicked
        nsView.onEscape = onEscape
    }
}

class MouseTrackingNSView: NSView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseClicked: (() -> Void)?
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

    override func mouseDown(with event: NSEvent) {
        onMouseClicked?()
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

// MARK: - Annotation Badge

/// Represents an annotation badge position in overlay-local coordinates for rendering
struct AnnotationBadge: Equatable {
    let id: UUID
    let number: Int
    let position: CGPoint
    let text: String
    let elementName: String
    let status: NoteStatus
    /// What the note needs, worded like the note window's label ("Question for you", "Done")
    let statusLabel: String
    /// The element's frame in AX coordinates: where it is now, adjusted for window movement
    let elementFrameAX: CGRect
    /// Loupe can't find the element anymore, so the badge marks where it was last seen
    var isElementMissing = false
    /// How to open the note: a click, or in a menu (where a click chooses the item) the spacebar
    let openHint: String

    /// The hit test rect for this badge (used for hover detection)
    var hitTestRect: CGRect {
        let size: CGFloat = 20
        return CGRect(
            x: position.x - size / 2,
            y: position.y - size / 2,
            width: size,
            height: size
        )
    }
}
