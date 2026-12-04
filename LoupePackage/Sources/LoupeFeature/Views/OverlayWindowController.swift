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
    private var displayLink: CVDisplayLink?
    private let overlayState = OverlayState()

    /// Local event monitor for capturing mouse clicks at the application level
    private var clickMonitor: Any?
    /// Redraws badges when notes change, including changes made by an agent
    private var notesSubscription: AnyCancellable?

    /// Whether inspection mode is active (controlled externally via toggle)
    public var isInspectionActive = false {
        didSet {
            guard isInspectionActive != oldValue else { return }
            window?.ignoresMouseEvents = !isInspectionActive

            if isInspectionActive {
                installClickMonitor()
            } else {
                removeClickMonitor()
                // Clear highlight and hide label when deactivating
                overlayState.highlightFrame = nil
                elementLabelController.hide()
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
    private let popoverController = AnnotationPopoverController()

    /// Controller for floating element label
    private let elementLabelController = ElementLabelWindowController()

    /// Tracks whether the annotation popover is currently active (modal state)
    /// When true, hover highlighting and click-to-inspect are blocked,
    /// and the overlay window ignores mouse events so clicks reach the popover
    private var isPopoverActive = false {
        didSet {
            guard isPopoverActive != oldValue else { return }
            // When popover is active, let mouse events pass through the overlay
            // to reach the PopoverPanel. Otherwise, respect isInspectionActive.
            if isPopoverActive {
                window?.ignoresMouseEvents = true
            } else {
                window?.ignoresMouseEvents = !isInspectionActive
            }
        }
    }

    /// Called when a note's window opens, with the note's id
    public var onNoteOpened: ((UUID) -> Void)?

    /// The note whose window is open, if any
    public var openNoteID: UUID? { popoverController.openNoteID }

    /// Open a note's window from outside the overlay, for example from a notification.
    /// Does nothing while another note window is open.
    public func showNote(id: UUID) {
        updateWindowFrame()
        openNote(id: id)
    }

    /// Callback triggered when user presses Escape to collapse the toolbar
    /// This allows the coordinator to handle the collapse and cleanup properly
    public var onRequestCollapse: (() -> Void)?

    /// Windows whose frames should be excluded from mouse event processing.
    /// Mouse moves and clicks within these windows will be passed through.
    private var exclusionWindows: [NSWindow] = []

    /// Guards against double-processing when click handling is deferred
    private var isPendingPopoverClick = false

    /// Container view that wraps NSHostingView (unflipped, for correct popover positioning)
    private var containerView: NSView?

    public init(
        inspector: AccessibilityInspector,
        targetApp: TargetApp,
        annotationStore: AnnotationStore,
        settings: LoupeSettings,
        noteLocator: NoteLocator? = nil
    ) {
        self.inspector = inspector
        self.targetApp = targetApp
        self.annotationStore = annotationStore
        self.settings = settings
        self.noteLocator = noteLocator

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
        updateWindowFrame()
        startTracking()
        setupWorkspaceObservers()

        notesSubscription = annotationStore.$annotations
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateAnnotationBadges()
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

    private func startTracking() {
        // Use CVDisplayLink for frame-perfect synchronization with display refresh
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)

        guard let displayLink = link else {
            // Fallback to timer if CVDisplayLink creation fails
            startTimerTracking()
            return
        }

        self.displayLink = displayLink

        // Create context to pass self reference to C callback
        displayLinkContext = DisplayLinkContext(controller: self)

        let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, context in
            guard let context = context else { return kCVReturnSuccess }
            let linkContext = Unmanaged<DisplayLinkContext>.fromOpaque(context).takeUnretainedValue()

            Task { @MainActor in
                linkContext.controller?.updateWindowFrame()
            }

            return kCVReturnSuccess
        }

        let contextPointer = Unmanaged.passUnretained(displayLinkContext!).toOpaque()
        CVDisplayLinkSetOutputCallback(displayLink, callback, contextPointer)
        CVDisplayLinkStart(displayLink)
    }

    /// Fallback timer-based tracking if CVDisplayLink fails
    private func startTimerTracking() {
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateWindowFrame()
            }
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

            if app.processIdentifier == targetPid {
                // Target app became active - show overlay
                Task { @MainActor in
                    self?.window?.orderFront(nil)
                    self?.updateWindowFrame()
                }
            } else if app.processIdentifier == loupePid {
                // Loupe itself became active - clear highlights but keep overlay window visible
                // This prevents highlighting Loupe's own UI elements while allowing
                // users to interact with Loupe's main window
                Task { @MainActor in
                    self?.overlayState.highlightFrame = nil
                    self?.elementLabelController.hide()
                }
            } else {
                // Some other app (not target, not Loupe) became active - hide everything
                Task { @MainActor in
                    self?.overlayState.highlightFrame = nil
                    self?.elementLabelController.hide()
                    self?.popoverController.dismiss(animated: false)
                    self?.window?.orderOut(nil)
                }
            }
        }
        workspaceObservers.append(activateObserver)
    }

    private func updateWindowFrame() {
        guard let targetFrame = inspector.getTargetWindowFrame() else { return }

        // Convert from AX coordinate system (origin at top-left of primary screen)
        // to AppKit coordinate system (origin at bottom-left)
        let screenHeight = NSScreen.primaryScreenHeight
        guard screenHeight > 0 else { return }

        let appKitFrame = NSRect(
            x: targetFrame.origin.x,
            y: screenHeight - targetFrame.origin.y - targetFrame.height,
            width: targetFrame.width,
            height: targetFrame.height
        )

        window?.setFrame(appKitFrame, display: true)

        // Update annotation badge positions for rendering
        updateAnnotationBadges()
    }

    /// Convert an AX frame (top-left origin) to AppKit screen coordinates (bottom-left origin)
    private func convertAXFrameToScreen(_ axFrame: CGRect) -> CGRect? {
        let primaryHeight = NSScreen.primaryScreenHeight
        guard primaryHeight > 0 else { return nil }
        return NSRect(
            x: axFrame.origin.x,
            y: primaryHeight - axFrame.origin.y - axFrame.height,
            width: axFrame.width,
            height: axFrame.height
        )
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
        updateWindowFrame()
    }

    /// Update cached annotation badge positions in local coordinates
    private func updateAnnotationBadges() {
        let currentWindowFrame = inspector.getTargetWindowFrame()
        let placed: [(annotation: Annotation, elementFrame: CGRect, corner: CGPoint)] = annotationStore.annotations.compactMap { annotation in
            // Where the element is now (it may have moved since the note was made), else where it was
            let elementFrame = noteLocator?.frame(for: annotation, currentWindowFrame: currentWindowFrame)
                ?? annotation.elementFrame(currentWindowFrame: currentWindowFrame)
            guard let localFrame = convertAXFrameToLocal(elementFrame) else { return nil }

            // Each badge starts at the top-right corner of its element
            return (annotation, elementFrame, CGPoint(x: localFrame.maxX - 10, y: localFrame.minY + 10))
        }
        // Notes on the same element would all land on that one corner, hiding all but one
        let positions = Self.spreadBadgePositions(placed.map(\.corner))

        overlayState.annotationBadges = zip(placed, positions).map { item, badgePosition in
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
                isElementMissing: noteLocator?.isMissing(annotation.id) ?? false
            )
        }
        // Keep an open note window's "can't find this element" line in step with its badge
        popoverController.elementsMissingDidChange(Set(overlayState.annotationBadges.filter(\.isElementMissing).map(\.id)))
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

        // Block hover highlighting when mouse is over an exclusion zone (e.g., toolbar)
        if isLocationInExclusionZone(screenLocation) {
            overlayState.highlightFrame = nil
            overlayState.hoveredBadgeIndex = nil
            elementLabelController.hide()
            return
        }

        // screenLocation is already in screen coordinates (bottom-left origin)
        // from NSEvent.mouseLocation - no window conversion needed

        // Only process mouse moves if the mouse is within our overlay window
        // (which is sized to match the target app's window)
        guard let window = window else { return }

        if !window.frame.contains(screenLocation) {
            // Mouse is outside the target app's window - clear highlight
            overlayState.highlightFrame = nil
            overlayState.hoveredBadgeIndex = nil
            elementLabelController.hide()
            return
        }

        // Block hover highlighting if the target app's window is NOT the frontmost
        // window at this position (i.e., another app's window is covering it)
        if !isTargetAppWindowFrontmostAt(screenLocation) {
            overlayState.highlightFrame = nil
            overlayState.hoveredBadgeIndex = nil
            elementLabelController.hide()
            return
        }

        // Convert screen location to local coordinates for badge hit testing
        let localLocation = convertScreenToLocal(screenLocation)

        // Check if hovering over any badge
        overlayState.hoveredBadgeIndex = nil

        if let localPoint = localLocation {
            // Later badges are drawn on top, so where two overlap the top one wins
            for (index, badge) in overlayState.annotationBadges.enumerated().reversed() {
                if badge.hitTestRect.contains(localPoint) {
                    overlayState.hoveredBadgeIndex = index
                    break
                }
            }
        }

        // If hovering over a badge, don't show element highlight
        if overlayState.hoveredBadgeIndex != nil {
            overlayState.highlightFrame = nil
            elementLabelController.hide()
            return
        }

        // Convert to AX coordinate system (flip Y using primary screen height)
        let primaryHeight = NSScreen.primaryScreenHeight
        guard primaryHeight > 0 else {
            print("[Loupe] handleMouseMoved: no primary screen")
            return
        }

        let axPoint = CGPoint(
            x: screenLocation.x,
            y: primaryHeight - screenLocation.y
        )

        // Query the accessibility element at this position
        inspector.updateElementAtPosition(axPoint)

        // Update highlight frame using shared coordinate conversion
        if let element = inspector.currentElement {
            let localFrame = convertAXFrameToLocal(element.frame)
            overlayState.highlightFrame = localFrame

            // Debug: Log highlight positioning (disabled - too noisy)
            // print("[Loupe] HIGHLIGHT: element.frame(AX)=\(element.frame) → localFrame=\(String(describing: localFrame))")

            // Show element label near the element (convert AX frame to screen coordinates)
            if let screenFrame = convertAXFrameToScreen(element.frame) {
                elementLabelController.show(for: element, highlightFrame: screenFrame, namingStyle: settings.namingStyle)
            }
        } else {
            overlayState.highlightFrame = nil
            elementLabelController.hide()
        }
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
    private func openNote(id: UUID) {
        guard !isPopoverActive,
              let badge = overlayState.annotationBadges.first(where: { $0.id == id }),
              let note = annotationStore.annotations.first(where: { $0.id == id }),
              let elementScreenFrame = convertAXFrameToScreen(badge.elementFrameAX) else {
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
        popoverController.elementsMissingDidChange(badge.isElementMissing ? [id] : [])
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

        guard let element = inspector.currentElement,
              let elementScreenFrame = convertAXFrameToScreen(element.frame) else {
            return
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
                _ = self.annotationStore.addAnnotation(
                    text: text,
                    for: element,
                    windowTitle: self.inspector.getTargetWindowTitle(),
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

    // MARK: - Lifecycle

    public override func close() {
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
            Text("\(badge.statusLabel). Click to open.")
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
struct AnnotationBadge {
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
