import AppKit
import SwiftUI

/// Setup's ask for notification permission, in Loupe's own words, before macOS shows its
/// generic prompt. Shown once Agent Link is on, since only agents ask questions.
struct QuestionNotificationsCard: View {
    private let permission = NotificationPermission.shared

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "bell.badge")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.loupeAccentText)
                .frame(width: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(PracticeCopy.notifyTitle)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                QuestionNotificationsStatus(permission: permission)
                if permission.state == .blocked {
                    // Under the text rather than beside it, so the title keeps the full width
                    Button(PracticeCopy.notifyOpenSettings) {
                        permission.openSystemSettings()
                    }
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }

            Spacer(minLength: 8)

            switch permission.state {
            case .notAsked:
                Button(PracticeCopy.notifyAllow) {
                    Task { await permission.request() }
                }
            case .blocked, .allowed, .unknown:
                EmptyView()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
        .accessibilityElement(children: .contain)
        .keepingNotificationPermissionCurrent(permission)
    }
}

/// One line under Settings' notification switch: an Allow button while macOS hasn't asked,
/// or how to turn notifications back on when they're off. The switch keeps the permission
/// current (see `keepingNotificationPermissionCurrent`), since this line is often empty and
/// SwiftUI never starts tasks on an empty view.
struct QuestionNotificationsSettingsLine: View {
    private let permission = NotificationPermission.shared

    var body: some View {
        Group {
            switch permission.state {
            case .notAsked:
                HStack(spacing: 8) {
                    Text(PracticeCopy.notifyAsk)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(PracticeCopy.notifyAllow) {
                        Task { await permission.request() }
                    }
                    .controlSize(.small)
                }
            case .blocked:
                HStack(spacing: 8) {
                    Text(PracticeCopy.notifyBlocked)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(PracticeCopy.notifyOpenSettings) {
                        permission.openSystemSettings()
                    }
                    .controlSize(.small)
                }
            case .allowed, .unknown:
                EmptyView()
            }
        }
        .font(.caption)
    }
}

/// The small status under the setup card's title
private struct QuestionNotificationsStatus: View {
    let permission: NotificationPermission

    var body: some View {
        Group {
            switch permission.state {
            case .allowed:
                Label(PracticeCopy.notifyOn, systemImage: "checkmark.circle.fill")
                    .labelStyle(GreenCheckLabelStyle())
            case .blocked:
                Text(PracticeCopy.notifyBlocked)
            case .notAsked, .unknown:
                Text(PracticeCopy.notifyAsk)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct GreenCheckLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(Color.green)
            configuration.title
        }
    }
}

extension View {
    /// Check with macOS when the view appears and whenever Loupe comes back to the front,
    /// since the person may have changed the setting in System Settings
    func keepingNotificationPermissionCurrent(_ permission: NotificationPermission = .shared) -> some View {
        self
            .task { await permission.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await permission.refresh() }
            }
    }
}
