import Foundation
@preconcurrency import ApplicationServices
import AppKit

/// Service that wraps macOS Accessibility APIs for UI element inspection
@MainActor
@Observable
public final class AccessibilityInspector {

    // MARK: - Published State

    public private(set) var isAccessibilityEnabled = false
    public private(set) var runningApps: [TargetApp] = []
    public private(set) var currentElement: AXElementInfo?

    // MARK: - Private State

    private var targetAppElement: AXUIElement?
    /// The same app, for reads that would rather go without an answer than wait for a busy app
    private(set) var quickTargetAppElement: AXUIElement?

    // MARK: - Initialization

    public init() {
        checkAccessibilityPermission()
        refreshRunningApps()
    }

    // MARK: - Permission Management

    /// Check if accessibility permission is granted
    public func checkAccessibilityPermission() {
        let trusted = AXIsProcessTrusted()
        print("[Loupe] Accessibility check: \(trusted ? "GRANTED" : "DENIED")")
        isAccessibilityEnabled = trusted
    }

    /// Request accessibility permission (shows system prompt)
    public func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        // Check again after a short delay (user might grant permission)
        Task {
            try? await Task.sleep(for: .seconds(1))
            checkAccessibilityPermission()
        }
    }

    // MARK: - App Management

    /// Refresh the list of running applications: apps with a Dock icon, and apps that live
    /// only in the menu bar (except Apple's own helpers)
    public func refreshRunningApps() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != ownPID }
            .filter { app in
                app.activationPolicy == .regular
                    || (app.activationPolicy == .accessory
                        && MenuBarAppFilter.isCandidate(bundleIdentifier: app.bundleIdentifier, bundleURL: app.bundleURL))
            }
            .map { TargetApp(from: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Set the target application to inspect
    public func setTargetApp(_ app: TargetApp) {
        targetAppElement = AXUIElementCreateApplication(app.id)
        quickTargetAppElement = NoteLocator.makeAppElement(pid: app.id, timeout: 0.25)
        currentElement = nil
    }

    /// Clear the target application
    public func clearTargetApp() {
        targetAppElement = nil
        quickTargetAppElement = nil
        currentElement = nil
    }

    // MARK: - Element Inspection
    //
    // Everything here asks the inspected app a question and waits for its answer. An app that's
    // busy, hung or paused in the debugger doesn't answer, so the waiting happens off the main
    // thread, where it can't freeze Loupe (see `AXReader`).

    /// What reading the element at a point came back with
    struct ElementReading: Sendable {
        var element: AXElementInfo?
        /// The app answered, so no element means there's nothing of the app's there
        var appIsResponding = true
    }

    /// What a new note keeps about its elements beyond what the hover or the box showed
    struct NoteDetails: Sendable {
        /// Everything about each element, by its id. Leaves out any that are gone, or that the
        /// app was too slow to answer for.
        var elements: [UUID: NoteElement] = [:]
        /// The title of the window the app was working in
        var windowTitle: String?
        /// The app stopped answering partway, so what's left out may still be there
        var isCutShort = false
    }

    /// How long reading a new note's elements may take. An app this slow leaves the rest of them
    /// with what was known when they were picked.
    nonisolated static let noteDetailsTimeLimit: Duration = .seconds(5)

    /// Read the app's element at a screen position (AX coordinates, top-left origin)
    /// - Parameter role: The kind of element to look for, when it's known. Text in the middle of
    ///   a list row then gives the row.
    func readElement(at screenPosition: CGPoint, role: String? = nil) async -> ElementReading {
        guard let app = targetAppElement.map(UncheckedElement.init) else { return ElementReading() }
        return await AXWork.run {
            let reader = AXReader()
            let hit = reader.element(at: screenPosition, in: app.element)
            let element = hit.map { hit in role.flatMap { reader.ancestor(of: hit, role: $0) } ?? hit }
            return ElementReading(element: element.flatMap(reader.info), appIsResponding: reader.stop == nil)
        }
    }

    /// Set the element under the pointer, which the overlay highlights and a click makes a note on
    func setCurrentElement(_ element: AXElementInfo?) {
        currentElement = element
    }

    /// Read what a new note keeps about its elements
    func readDetails(of picked: [PickedElement]) async -> NoteDetails {
        let app = quickTargetAppElement.map(UncheckedElement.init)
        return await AXWork.run {
            let reader = AXReader(timeLimit: Self.noteDetailsTimeLimit)
            var details = NoteDetails()
            details.windowTitle = app
                .flatMap { reader.mainWindow(of: $0.element) }
                .flatMap { reader.string($0, kAXTitleAttribute) }
            for item in picked {
                guard let element = item.element?.element else { continue }
                // The hover already read everything else about an element that was clicked
                let info = item.info ?? reader.info(for: element)
                let attributes = reader.allAttributes(of: element)
                guard reader.stop == nil else { break }
                if let info { details.elements[item.id] = NoteElement(info, id: item.id, allAttributes: attributes) }
            }
            details.isCutShort = reader.stop != nil
            return details
        }
    }

    // MARK: - Several Elements at Once

    /// Start reading the window under a point, for a box being dragged from there
    /// - Parameter onUpdate: Called on the main thread as more is read
    func scanWindow(at start: CGPoint, onUpdate: @escaping @MainActor @Sendable () -> Void) -> WindowScan? {
        quickTargetAppElement.map { WindowScan(app: $0, start: start, onUpdate: onUpdate) }
    }

    // MARK: - Search (read-only, used by Agent Link)

    /// Whether an app is selected for inspection
    public var hasTargetApp: Bool { targetAppElement != nil }

    /// Search the selected app for elements by name or role (see `ElementFinder`)
    func findElements(matching query: String, role: String?, limit: Int) async -> ElementFindResult {
        guard let app = targetAppElement.map(UncheckedElement.init) else { return ElementFindResult() }
        return await AXWork.run(on: AXWork.search) {
            ElementFinder.find(query, role: role, limit: limit, in: app.element)
        }
    }

    // MARK: - Bringing an App Forward

    /// Bring an app to the front, as clicking its Dock icon would. Used only when the person
    /// opens a note (from its notification) or comes back to one they were writing, so the
    /// element the note points at is visible.
    /// It never clicks or types in the app.
    func bringAppToFront(pid: pid_t) async {
        await AXWork.run {
            _ = AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    // MARK: - Window Tracking

    /// Read the frame of the window the app is working in (AX coordinates, top-left origin)
    func readTargetWindowFrame() async -> CGRect? {
        guard let app = targetAppElement.map(UncheckedElement.init) else { return nil }
        return await AXWork.run {
            let reader = AXReader()
            return reader.mainWindow(of: app.element).flatMap(reader.frame)
        }
    }

    /// Read the title of the window the app is working in. Gives up quickly on a busy app.
    func readTargetWindowTitle() async -> String? {
        guard let app = quickTargetAppElement.map(UncheckedElement.init) else { return nil }
        return await AXWork.run {
            let reader = AXReader()
            return reader.mainWindow(of: app.element).flatMap { reader.string($0, kAXTitleAttribute) }
        }
    }
}
