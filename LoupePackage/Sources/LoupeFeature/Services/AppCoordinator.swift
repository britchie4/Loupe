import AppKit
import SwiftUI

/// Coordinates global app state and controllers
@MainActor
@Observable
public final class AppCoordinator {

    // MARK: - UserDefaults Keys

    private enum DefaultsKeys {
        static let lastSelectedAppBundleID = "lastSelectedAppBundleID"
        static let hasShownPermissionPanel = "hasShownPermissionPanel"
    }

    // MARK: - Controllers

    public let floatingToolbar = FloatingToolbarWindowController()
    private let onboardingWindow = OnboardingWindowController()
    private let toolbarTipController = ToolbarTipWindowController()

    // MARK: - Shared State

    /// The accessibility inspector shared across the app
    public let inspector = AccessibilityInspector()

    /// The currently selected target app
    public var selectedApp: TargetApp? {
        didSet {
            annotationStore.selectApp(key: selectedApp?.notesKey)

            if let app = selectedApp {
                inspector.setTargetApp(app)
                // Persist the selection
                UserDefaults.standard.set(app.bundleIdentifier, forKey: DefaultsKeys.lastSelectedAppBundleID)
            } else {
                // Keep the remembered app, so it comes back on its own when it relaunches
                inspector.clearTargetApp()
            }

            if let app = selectedApp, let previous = oldValue, previous.notesKey == app.notesKey,
               !inspector.runningApps.contains(previous),
               let overlayController, overlayController.hasUnfinishedNote {
                // The same app, started again while a note is half-written: go on with that note
                overlayController.appDidReturn(as: app)
                noteLocator.start(app: app)
            } else if floatingToolbar.isExpanded {
                // If toolbar is expanded, restart inspection on the new app
                stopInspection()
                if selectedApp != nil {
                    startInspection()
                }
            }

            // Update toolbar with new app selection
            floatingToolbar.updateSelectedApp(selectedApp)
            publishAppList()
        }
    }

    /// Whether inspection mode is active (derived from toolbar expanded state)
    public var isInspecting: Bool {
        floatingToolbar.isExpanded && overlayController != nil
    }

    /// The overlay controller (created when inspection starts)
    public private(set) var overlayController: OverlayWindowController?

    /// Persistent annotation store (survives across inspection sessions)
    public let annotationStore: AnnotationStore

    /// Finds notes' elements again after the app's layout changes, so badges follow them
    public let noteLocator: NoteLocator

    /// Each app's half-written note. Agents don't get to see these.
    @ObservationIgnored private let drafts = NoteDraftStore(fileURL: NoteDraftStore.defaultFileURL)

    /// Tells the person when an agent asks a question (made when the app starts)
    @ObservationIgnored private var questionNotifier: QuestionNotifier?

    /// Checks for and installs new Loupe releases
    public let updater = SoftwareUpdater()

    /// Connects Loupe to coding agents (off until the user turns it on)
    public let agentLink = AgentLinkServer.shared
    private var agentLinkObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Apps the person switched to, most recent first, so the picker can list them first
    private var recentAppIDs: [pid_t] = []

    /// ⌃⌘L: starts or stops inspecting, from any app. Held while Loupe runs.
    private let inspectionShortcut = GlobalHotKey(.toggleInspection)

    // MARK: - Initialization

    public init() {
        let store = AnnotationStore()
        annotationStore = store
        noteLocator = NoteLocator(store: store)
        setupCallbacks()
    }

    // MARK: - Setup

    private func setupCallbacks() {
        // Floating toolbar expand/collapse callbacks
        floatingToolbar.onExpand = { [weak self] in
            self?.startInspection()
        }

        floatingToolbar.onCollapse = { [weak self] in
            self?.stopInspectionAndReleaseFocus()
        }

        floatingToolbar.onCopyFeedback = { [weak self] in
            self?.copyFeedbackToClipboard()
        }

        floatingToolbar.onClearAnnotations = { [weak self] in
            self?.clearAnnotations()
        }

        floatingToolbar.onUndoClear = { [weak self] in
            self?.annotationStore.undoClear()
        }

        floatingToolbar.onAppSelected = { [weak self] app in
            self?.selectedApp = app
        }

        floatingToolbar.onRefreshApps = { [weak self] in
            self?.refreshApps()
        }

        floatingToolbar.onCheckForUpdates = { [weak self] in
            self?.updater.checkForUpdates()
        }

        inspectionShortcut.onPress = { [weak self] in
            self?.toggleInspectionFromShortcut()
        }
    }

    // MARK: - Inspection Control

    private func startInspection() {
        guard let app = selectedApp else {
            // No app selected: stay open so the person can pick one from the toolbar
            return
        }

        // Create overlay
        noteLocator.start(app: app)
        let controller = OverlayWindowController(
            inspector: inspector,
            targetApp: app,
            annotationStore: annotationStore,
            settings: floatingToolbar.settings,
            noteLocator: noteLocator
        )

        // Register the toolbar window as an exclusion zone so mouse events
        // over the toolbar are passed through instead of being consumed
        if let toolbarWindow = floatingToolbar.window {
            controller.addExclusionWindow(toolbarWindow)
        }

        // Wire up Escape key to collapse the toolbar
        controller.onRequestCollapse = { [weak self] in
            self?.floatingToolbar.isExpanded = false
        }

        controller.onNoteOpened = { [weak self] id in
            self?.questionNotifier?.clearNotifications(forNote: id)
        }

        controller.onReturnToApp = { [weak self] in
            // The one that's running now, if it was restarted
            guard let self, let app = self.selectedApp else { return }
            Task { await self.bringToFront(app) }
        }

        controller.drafts = drafts
        controller.onNoteClosed = { [weak self] in
            // An app that quit stays selected only as long as a half-written note waits for it.
            // The list is read again because macOS doesn't say when a menu-bar-only app opens
            // or quits.
            DispatchQueue.main.async { self?.refreshApps() }
        }

        controller.isInspectionActive = true
        controller.showWindow(nil)
        overlayController = controller

        // Connect toolbar to annotation store for badge updates
        floatingToolbar.setAnnotationStore(annotationStore)

        // Bring target app forward AFTER overlay is shown
        // (showWindow can steal focus, so activate must come last).
        // A note that was left half-written brings the app forward itself.
        // A menu-bar-only app has no window to bring forward; its menus open from its icon.
        if !controller.reopenDraft(), !app.isMenuBarOnlyNow,
           let runningApp = NSRunningApplication(processIdentifier: app.id) {
            runningApp.activate(options: [])
        }

        // Force badge refresh after window is fully shown (fixes timing issue)
        DispatchQueue.main.async {
            controller.refreshAnnotationBadges()
        }
    }

    private func stopInspection() {
        noteLocator.stop()
        overlayController?.isInspectionActive = false
        overlayController?.close()
        overlayController = nil
    }

    /// ⌃⌘L: stop inspecting if Loupe is, otherwise start inspecting the app in front
    /// (or the app already picked, when Loupe itself or an app it can't inspect is in front)
    func toggleInspectionFromShortcut() {
        if floatingToolbar.isExpanded {
            floatingToolbar.isExpanded = false
            return
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           pid != ProcessInfo.processInfo.processIdentifier {
            // The list is usually current; refresh only for an app that opened since
            if !inspector.runningApps.contains(where: { $0.id == pid }) {
                inspector.refreshRunningApps()
            }
            if let app = inspector.runningApps.first(where: { $0.id == pid }), selectedApp != app {
                selectedApp = app
            }
        }
        if !floatingToolbar.isVisible { floatingToolbar.show() }
        // Expanding starts inspecting, or offers the app list when no app is picked yet
        floatingToolbar.isExpanded = true
    }

    /// Stop inspection when user collapses the toolbar.
    /// Target app already has focus (it was activated on expand).
    private func stopInspectionAndReleaseFocus() {
        stopInspection()
        // The app may have quit while a half-written note was waiting for it
        DispatchQueue.main.async { [weak self] in self?.refreshApps() }
    }

    // MARK: - Services

    private let feedbackGenerator = FeedbackOutputGenerator()
    private let richClipboard = RichClipboard()

    // MARK: - Actions

    /// Copy all annotations as markdown to clipboard
    public func copyFeedbackToClipboard() {
        guard let app = selectedApp else { return }

        let settings = floatingToolbar.settings
        // Done and dismissed notes need no more work, so leave them out
        let notes = annotationStore.annotations.filter { $0.status.isOpen }

        Task {
            // Generate markdown with selected settings. The title takes a quarter of a second at
            // most: a busy app's notes are copied without it.
            let markdown = feedbackGenerator.generateMarkdown(
                annotations: notes,
                appName: app.name,
                bundleIdentifier: app.bundleIdentifier,
                windowTitle: await inspector.readTargetWindowTitle(),
                settings: settings
            )

            // Copy to clipboard
            richClipboard.copyText(markdown)
        }
    }

    /// Clear the selected app's notes. The toolbar offers Undo afterwards.
    public func clearAnnotations() {
        annotationStore.clear()
        floatingToolbar.refreshContent()
    }

    // MARK: - Lifecycle

    /// Show the floating toolbar
    public func showToolbar() {
        floatingToolbar.show()
    }

    /// Refresh running apps list
    public func refreshApps() {
        inspector.refreshRunningApps()
        // Update toolbar with the new app list
        publishAppList()
        reconcileSelectedApp()
    }

    /// Keep the selection pointing at a running app: follow it when it relaunches,
    /// let go when it quits, and pick the remembered app back up when it returns.
    /// While a note is half-written, wait for the app instead of letting go.
    private func reconcileSelectedApp() {
        let apps = inspector.runningApps
        guard let current = selectedApp else {
            restoreLastSelectedApp()
            return
        }
        if apps.contains(current) { return }

        // Going by the same key as its notes also works for an app that was run from a terminal,
        // which has no bundle identifier
        if let relaunched = apps.first(where: { $0.notesKey == current.notesKey }) {
            selectedApp = relaunched
        } else if let overlayController, overlayController.hasUnfinishedNote {
            overlayController.appDidQuit()
        } else {
            selectedApp = nil
        }
    }

    /// Give the toolbar the open apps: the selected one first, then the most recently used
    private func publishAppList() {
        floatingToolbar.updateAvailableApps(AppListOrdering.ordered(
            inspector.runningApps,
            selectedID: selectedApp?.id,
            recentIDs: recentAppIDs
        ))
    }

    /// Refresh the app list whenever an app opens or quits, and note which app was used last
    private func observeRunningApps() {
        guard workspaceObservers.isEmpty else { return }
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            recentAppIDs = [frontmost.processIdentifier]
        }
        let center = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification
        ]
        workspaceObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshApps()
                }
            }
        }
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, let pid, pid != ProcessInfo.processInfo.processIdentifier else { return }
                if !self.inspector.runningApps.contains(where: { $0.id == pid }) {
                    // One that a half-written note waits for can come to the front before macOS
                    // says it has opened. Reading the list takes a moment, and the note may be
                    // busy holding on to the keyboard just now.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.refreshApps() }
                }
                self.recentAppIDs = AppListOrdering.noting(pid, in: self.recentAppIDs)
                self.publishAppList()
            }
        })
        // macOS doesn't announce an app without a Dock icon, such as a menu bar app. Only the list
        // of running apps shows that it opened or quit.
        workspaceObservers.append(NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { [weak self] _, change in
            let changes = (change.oldValue ?? []).map { _ in RunningAppChange.quit }
                + (change.newValue ?? []).map { RunningAppChange.opened($0.processIdentifier, notesKey: $0.notesKey) }
            MainActor.assumeIsolated { changes.forEach { self?.catchUp(with: $0) } }
        })
    }

    /// Follow the app Loupe works with when it opened or quit and macOS doesn't announce it
    private func catchUp(with change: RunningAppChange) {
        Task { [weak self] in
            // macOS announces an app when it has finished opening, if it's going to. A few apps
            // never say that they have, so there's an end to the waiting.
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.hasMissed(change) else { return }
                if !self.isAppOpening { break }
            }
            self?.refreshApps()
        }
    }

    private func hasMissed(_ change: RunningAppChange) -> Bool {
        change.isMissed(
            selected: selectedApp,
            isListed: selectedApp?.isListed ?? false,
            isGone: overlayController?.isAppGone ?? false,
            remembered: rememberedAppKey
        )
    }

    /// Whether the app Loupe works with, or picks up when it opens, is opening and not ready yet
    private var isAppOpening: Bool {
        let key = selectedApp?.notesKey ?? rememberedAppKey
        return NSWorkspace.shared.runningApplications.contains { !$0.isFinishedLaunching && $0.notesKey == key }
    }

    /// The app Loupe picks up again when it opens, while none is selected
    private var rememberedAppKey: String? {
        UserDefaults.standard.string(forKey: DefaultsKeys.lastSelectedAppBundleID)
    }

    // MARK: - App Lifecycle (called from AppDelegate)

    /// Setup's hands-on practice. Agent Link's tools reach the practice note through it.
    public var practiceSession: PracticeSession { onboardingWindow.practice }

    /// Setup can connect an agent before the app proper starts, so Agent Link is made ready here too
    private func prepareSetup() {
        configureAgentLink()
        onboardingWindow.settings = floatingToolbar.settings
        practiceSession.connectedAgent = { [agentLink] in
            guard agentLink.status == .listening, let name = agentLink.connectedAgents.first else { return nil }
            return PracticeCopy.displayName(forAgent: name)
        }
    }

    /// Show the onboarding window for first-time permission setup
    public func showOnboarding() {
        prepareSetup()
        onboardingWindow.show { [weak self] in
            self?.startApp()
        }
    }

    /// Open the hands-on practice by itself (from the menu bar), for people who are already set up
    public func showPractice() {
        prepareSetup()
        onboardingWindow.showPractice()
    }

    /// Start the app after permission is granted
    public func startApp() {
        // Refresh apps and restore last selection
        refreshApps()
        restoreLastSelectedApp()
        observeRunningApps()
        configureAgentLink()
        configureQuestionNotifications()
        inspectionShortcut.register()

        // Show the floating toolbar with a fade-in
        if let toolbarWindow = floatingToolbar.window {
            toolbarWindow.alphaValue = 0
        }
        showToolbar()
        if let toolbarWindow = floatingToolbar.window {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.4
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                toolbarWindow.animator().alphaValue = 1
            }
        }

        // Show toolbar tooltip after fade-in completes (0.4s animation + 0.4s extra delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, let toolbarWindow = self.floatingToolbar.window else { return }
            self.toolbarTipController.showIfNeeded(relativeTo: toolbarWindow)
        }

        // Update toolbar with initial state
        publishAppList()
        floatingToolbar.updateSelectedApp(selectedApp)
    }

    // MARK: - Agent Link

    /// Give agents their tools, and follow the Agent Link setting
    private func configureAgentLink() {
        agentLink.tools = AgentLinkTools.make(coordinator: self)
        agentLink.setEnabled(floatingToolbar.settings.agentLinkEnabled)

        guard agentLinkObserver == nil else { return }
        agentLinkObserver = NotificationCenter.default.addObserver(
            forName: LoupeSettings.agentLinkEnabledDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.agentLink.setEnabled(self.floatingToolbar.settings.agentLinkEnabled)
            }
        }
    }

    // MARK: - Question Notifications

    private func configureQuestionNotifications() {
        guard questionNotifier == nil else { return }
        let notifier = QuestionNotifier(store: annotationStore, settings: floatingToolbar.settings)
        notifier.onOpenNote = { [weak self] id in self?.openNote(id: id) }
        notifier.isNoteOpen = { [weak self] id in self?.overlayController?.openNoteID == id }
        questionNotifier = notifier
    }

    /// Open a note's window at its element from outside the overlay, for example when the
    /// person clicks a notification. Selects the note's app and starts inspecting if needed.
    /// If the app isn't running, there's nothing to point at, so Loupe's toolbar comes forward.
    public func openNote(id: UUID) {
        guard let note = annotationStore.note(id: id) else { return }
        inspector.refreshRunningApps()
        guard let app = inspector.runningApps.first(where: { $0.notesKey == note.appKey }) else {
            floatingToolbar.show()
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        if selectedApp != app { selectedApp = app }
        if !floatingToolbar.isVisible { floatingToolbar.show() }
        if !floatingToolbar.isExpanded || overlayController == nil {
            // Expanding starts inspecting
            floatingToolbar.isExpanded = true
        }
        // The note points at something in the app, so the app has to be in front first.
        // A menu-bar-only app has nothing to bring forward: its note opens at its menu bar icon.
        Task { [weak self] in
            if !app.isMenuBarOnlyNow {
                await self?.bringToFront(app)
            }
            self?.overlayController?.showNote(id: id)
        }
    }

    /// Bring an app to the front and wait, briefly, until it's there.
    ///
    /// Since macOS 14, macOS can decline one app's request to activate another, for example
    /// while Loupe is still becoming active after a notification click. Declined requests
    /// left the note floating beside an app hidden behind other windows. So Loupe asks the
    /// app itself to come forward through Accessibility (as clicking its Dock icon would),
    /// also hands over activation when Loupe is active, and keeps asking until the app is
    /// in front or about two seconds pass.
    private func bringToFront(_ app: TargetApp) async {
        guard let running = NSRunningApplication(processIdentifier: app.id) else { return }
        for attempt in 0..<20 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.id {
                // Let the overlay settle over the app's window before placing the note
                try? await Task.sleep(for: .milliseconds(250))
                return
            }
            if attempt % 4 == 0 {
                if NSApp.isActive {
                    NSApp.yieldActivation(to: running)
                    running.activate(from: .current, options: [])
                }
                await inspector.bringAppToFront(pid: app.id)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Restore the previously selected app if it's still running
    private func restoreLastSelectedApp() {
        guard let lastBundleID = UserDefaults.standard.string(forKey: DefaultsKeys.lastSelectedAppBundleID) else {
            return
        }

        // Find the app in running apps
        if let matchingApp = inspector.runningApps.first(where: { $0.bundleIdentifier == lastBundleID }) {
            selectedApp = matchingApp
        }
    }

    /// Ensure toolbar is visible (called when app becomes active)
    public func ensureToolbarVisible() {
        if !floatingToolbar.isVisible {
            floatingToolbar.show()
        }
    }

    /// Cleanup before app terminates
    public func cleanup() {
        inspectionShortcut.unregister()
        agentLink.stop()
        stopInspection()
        drafts.saveNow()
        onboardingWindow.dismiss()
        toolbarTipController.dismiss()
    }
}
