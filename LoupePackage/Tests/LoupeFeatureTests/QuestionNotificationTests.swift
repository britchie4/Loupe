import Testing
import Foundation
import Combine
import ApplicationServices
import UserNotifications
@testable import LoupeFeature

/// Telling the person when an agent asks a question
@MainActor
struct QuestionNotificationTests {

    private let store = AnnotationStore(fileURL: nil)
    private var asked: [Annotation] { collected.value }
    private let collected = CurrentValueSubject<[Annotation], Never>([])
    private let subscription: AnyCancellable

    init() {
        let collected = collected
        subscription = store.agentAskedQuestion.sink { collected.value.append($0) }
        store.selectApp(key: "com.example.app")
    }

    private func addNote() -> Annotation {
        store.addAnnotation(
            text: "Make it blue",
            for: AXElementInfo(
                role: "AXButton",
                identifier: nil,
                title: "Save",
                value: nil,
                frame: CGRect(x: 10, y: 20, width: 60, height: 24),
                hierarchyPath: [HierarchyNode(role: "AXWindow", title: "Main"), HierarchyNode(role: "AXButton", title: "Save")],
                element: AXUIElementCreateSystemWide()
            ),
            appName: "Example",
            bundleIdentifier: "com.example.app"
        )
    }

    @Test func agentQuestionIsAnnounced() {
        let note = addNote()
        store.addReply(id: note.id, text: "Which blue, the accent or system blue?", author: .agent)
        #expect(asked.count == 1)
        #expect(asked.first?.id == note.id)
    }

    @Test func questionAskedWhileMarkingSeenIsAnnounced() {
        let note = addNote()
        store.setStatus(id: note.id, to: .seen, message: "Should the hover state change too?")
        #expect(asked.count == 1)
    }

    @Test func updatesAndUserRepliesAreNotAnnounced() {
        let note = addNote()
        store.addReply(id: note.id, text: "Working on it.", author: .agent)
        store.addUserReply(id: note.id, text: "Is this clear?")
        store.setStatus(id: note.id, to: .seen)
        // A finished note doesn't wait on the person, even if the message ends with a question
        store.setStatus(id: note.id, to: .done, message: "Done in HeaderView.swift. Anything else?")
        #expect(asked.isEmpty)
    }

    @Test func notificationSaysWhichNoteAndWhatWasAsked() throws {
        let note = addNote()
        let updated = try #require(store.addReply(id: note.id, text: "Which blue?", author: .agent))
        let content = try #require(QuestionNotifier.content(for: updated))
        #expect(content.title == "Your agent has a question")
        #expect(content.subtitle == "Note 1 on Button \u{201C}Save\u{201D} in Example")
        #expect(content.body == "Which blue?")
        // No em dashes in anything the person reads
        #expect(![content.title, content.subtitle].contains { $0.contains("\u{2014}") })
    }

    @Test func noNotificationContentWhenThePersonSpokeLast() throws {
        let note = addNote()
        store.addReply(id: note.id, text: "Which blue?", author: .agent)
        let answered = try #require(store.addUserReply(id: note.id, text: "System blue"))
        #expect(QuestionNotifier.content(for: answered) == nil)
    }
}

/// Loupe's own ask for notification permission follows what macOS says
struct NotificationPermissionTests {
    @Test func macOSAnswersMapToWhatLoupeShows() {
        #expect(NotificationPermission.state(for: .notDetermined) == .notAsked)
        #expect(NotificationPermission.state(for: .denied) == .blocked)
        #expect(NotificationPermission.state(for: .authorized) == .allowed)
        #expect(NotificationPermission.state(for: .provisional) == .allowed)
    }
}

/// Open Settings takes the person to Loupe's own notification settings
struct NotificationSettingsLinkTests {
    @Test func linkOpensLoupesNotificationSettings() {
        #expect(NotificationPermission.settingsURL(bundleIdentifier: "com.smughead.Loupe")?.absoluteString
            == "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.smughead.Loupe")
        #expect(NotificationPermission.settingsURL(bundleIdentifier: nil)?.absoluteString
            == "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }
}
