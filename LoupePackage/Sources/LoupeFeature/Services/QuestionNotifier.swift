import AppKit
import Combine
import UserNotifications

/// Shows a Mac notification when a coding agent asks a question on a note, so the person finds
/// out without watching the badges or the menu bar dot. Clicking the notification opens the note.
///
/// macOS asks the person for permission the first time an agent asks a question. If they say
/// no, Loupe still shows the coral dot in the menu bar and the "Question for you" label.
@MainActor
final class QuestionNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// What a question notification says
    struct Content: Equatable {
        let title: String
        let subtitle: String
        let body: String
    }

    /// Key in the notification's user info that holds the note's id
    nonisolated static let noteIDKey = "noteID"

    private let settings: LoupeSettings
    private let center = UNUserNotificationCenter.current()
    private var subscription: AnyCancellable?

    /// Opens a note's window when the person clicks its notification
    var onOpenNote: ((UUID) -> Void)?
    /// Whether a note's window is open, in which case the person already sees the question arrive
    var isNoteOpen: ((UUID) -> Bool)?

    init(store: AnnotationStore, settings: LoupeSettings) {
        self.settings = settings
        super.init()
        center.delegate = self
        subscription = store.agentAskedQuestion
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                MainActor.assumeIsolated { self?.notify(about: note) }
            }
    }

    /// What the notification for a note's newest question says, or nil when its newest
    /// message isn't from an agent
    nonisolated static func content(for note: Annotation, namingStyle: NamingStyle = .humanized) -> Content? {
        guard let question = note.replies.last, question.author == .agent else { return nil }
        let element = note.displayLabel(style: namingStyle)
        let place = note.appName.isEmpty ? element : "\(element) in \(note.appName)"
        return Content(
            title: "Your agent has a question",
            subtitle: "Note \(note.badgeNumber) on \(place)",
            body: question.text
        )
    }

    private func notify(about note: Annotation) {
        guard settings.notifyOnAgentQuestions,
              isNoteOpen?(note.id) != true,
              let text = Self.content(for: note, namingStyle: settings.namingStyle),
              let question = note.replies.last else { return }

        let content = UNMutableNotificationContent()
        content.title = text.title
        content.subtitle = text.subtitle
        content.body = text.body
        content.sound = .default
        // Questions on the same note stack together in Notification Center
        content.threadIdentifier = note.id.uuidString
        content.userInfo = [Self.noteIDKey: note.id.uuidString]
        let request = UNNotificationRequest(identifier: question.id.uuidString, content: content, trigger: nil)

        let center = center
        Task {
            // The first time, macOS asks the person; after that it answers with their choice
            let allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
            await NotificationPermission.shared.refresh()
            guard allowed else { return }
            try? await center.add(request)
        }
    }

    /// Take a note's notifications away once its window is opened, since they've been seen
    func clearNotifications(forNote id: UUID) {
        let center = center
        Task {
            let delivered = await center.deliveredNotifications()
            let ids = delivered
                .filter { $0.request.content.threadIdentifier == id.uuidString }
                .map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Loupe's toolbar is often the active app, so show the banner then too,
    /// unless the note is already open in front of the person
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let noteID = (notification.request.content.userInfo[Self.noteIDKey] as? String).flatMap(UUID.init(uuidString:))
        let isOpen = await MainActor.run { noteID.map { self.isNoteOpen?($0) == true } ?? false }
        return isOpen ? [] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let noteID = (response.notification.request.content.userInfo[Self.noteIDKey] as? String)
                .flatMap(UUID.init(uuidString:)) else { return }
        await MainActor.run { self.onOpenNote?(noteID) }
    }
}
