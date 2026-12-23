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

    /// What a new note keeps about its element beyond what the hover shows
    struct NoteContext: Sendable {
        /// Every accessibility attribute, for Forensic output and agents
        var allAttributes: [String: String]
        /// The title of the window the app was working in
        var windowTitle: String?
    }

    /// Read the app's element at a screen position (AX coordinates, top-left origin)
    func readElement(at screenPosition: CGPoint) async -> ElementReading {
        guard let app = targetAppElement.map(UncheckedElement.init) else { return ElementReading() }
        return await AXWork.run {
            let reader = AXReader()
            let element = reader.element(at: screenPosition, in: app.element).flatMap(reader.info)
            return ElementReading(element: element, appIsResponding: reader.stop == nil)
        }
    }

    /// Set the element under the pointer, which the overlay highlights and a click makes a note on
    func setCurrentElement(_ element: AXElementInfo?) {
        currentElement = element
    }

    /// Read what a new note keeps about its element
    func readNoteContext(for element: AXElementInfo) async -> NoteContext {
        let target = UncheckedElement(element: element.element)
        let app = quickTargetAppElement.map(UncheckedElement.init)
        return await AXWork.run {
            let reader = AXReader()
            let attributes = reader.allAttributes(of: target.element)
            let window = app.flatMap { reader.mainWindow(of: $0.element) }
            return NoteContext(
                allAttributes: attributes,
                windowTitle: window.flatMap { reader.string($0, kAXTitleAttribute) }
            )
        }
    }

    // MARK: - Region Selection

    /// Find all elements within a screen region
    /// - Parameter region: The region in AX coordinates (top-left origin)
    /// - Returns: Array of elements found within the region
    public func elementsInRegion(_ region: CGRect) -> [AXElementInfo] {
        guard let app = targetAppElement else { return [] }
        let reader = AXReader()

        var elements: [AXElementInfo] = []
        var seenFrames = Set<String>()

        // Sample points in a grid pattern within the region
        let stepSize: CGFloat = 20  // Sample every 20 points
        var y = region.minY + stepSize / 2

        while y < region.maxY {
            var x = region.minX + stepSize / 2
            while x < region.maxX {
                if let element = reader.element(at: CGPoint(x: x, y: y), in: app).flatMap(reader.info) {
                    // Use frame as a unique identifier to deduplicate
                    let frameKey = "\(element.frame.origin.x),\(element.frame.origin.y),\(element.frame.width),\(element.frame.height)"
                    if !seenFrames.contains(frameKey) {
                        seenFrames.insert(frameKey)
                        elements.append(element)
                    }
                }
                x += stepSize
            }
            y += stepSize
        }

        return elements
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
    /// opens a note (from its notification), so the element the note points at is visible.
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
