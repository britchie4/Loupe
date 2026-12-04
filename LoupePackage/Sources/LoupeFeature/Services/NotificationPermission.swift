import AppKit
import Observation
import UserNotifications

/// Whether Loupe may show notifications, and a way to ask.
///
/// macOS writes the permission prompt itself and apps can't change its words, so Loupe
/// explains why in its own words (in setup and Settings) and asks only when the person
/// clicks Allow. If they never do, Loupe asks the first time an agent has a question.
@MainActor
@Observable
public final class NotificationPermission {
    public static let shared = NotificationPermission()

    public enum State: Equatable, Sendable {
        /// Not checked yet
        case unknown
        /// macOS hasn't asked the person yet
        case notAsked
        case allowed
        /// The person said no, or turned Loupe's notifications off in System Settings
        case blocked
    }

    public private(set) var state: State = .unknown

    /// Read the current answer from macOS
    public func refresh() async {
        #if DEBUG
        // Development only: `-LoupeNotificationPreview notAsked` (or allowed, blocked) shows that
        // state without changing System Settings, so each look can be checked
        switch UserDefaults.standard.string(forKey: "LoupeNotificationPreview") {
        case "notAsked": state = .notAsked; return
        case "allowed": state = .allowed; return
        case "blocked": state = .blocked; return
        default: break
        }
        #endif
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        state = Self.state(for: status)
    }

    /// Show macOS's permission prompt (it only appears while the person hasn't answered yet)
    public func request() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        await refresh()
    }

    /// Open Loupe's page in System Settings > Notifications, where the person can turn
    /// notifications back on after saying no (macOS never asks a second time)
    public func openSystemSettings() {
        if let url = Self.settingsURL(bundleIdentifier: Bundle.main.bundleIdentifier),
           NSWorkspace.shared.open(url) {
            return
        }
        if let url = Self.settingsURL(bundleIdentifier: nil) {
            NSWorkspace.shared.open(url)
        }
    }

    /// System Settings' Notifications page, opened at one app's settings when given its bundle identifier
    nonisolated static func settingsURL(bundleIdentifier: String?) -> URL? {
        var text = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        if let bundleIdentifier, !bundleIdentifier.isEmpty { text += "?id=\(bundleIdentifier)" }
        return URL(string: text)
    }

    nonisolated static func state(for status: UNAuthorizationStatus) -> State {
        switch status {
        case .notDetermined: return .notAsked
        case .denied: return .blocked
        default: return .allowed
        }
    }
}
