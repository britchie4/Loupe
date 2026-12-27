import Testing
import AppKit
@testable import LoupeFeature

/// The app picker's order and search, and where the toolbar icon is allowed to sit
@MainActor
struct AppListTests {

    private let apps = [
        TargetApp(id: 1, name: "Claude"),
        TargetApp(id: 2, name: "Finder"),
        TargetApp(id: 3, name: "TextEdit"),
        TargetApp(id: 4, name: "Spotify"),
        TargetApp(id: 5, name: "Font Book")
    ]

    @Test func selectedAppComesFirstThenRecentThenAlphabetical() {
        let ordered = AppListOrdering.ordered(apps, selectedID: 3, recentIDs: [4, 2, 3])
        #expect(ordered.map(\.name) == ["TextEdit", "Spotify", "Finder", "Claude", "Font Book"])
    }

    @Test func noSelectionOrRecentsIsAlphabetical() {
        let ordered = AppListOrdering.ordered(apps, selectedID: nil, recentIDs: [])
        #expect(ordered.map(\.name) == ["Claude", "Finder", "Font Book", "Spotify", "TextEdit"])
    }

    @Test func searchPutsNamesThatStartWithTheTextFirst() {
        #expect(AppListOrdering.filtered(apps, query: "te").map(\.name) == ["TextEdit"])
        // "Book" starts a word in "Font Book"; "o" only appears inside the others
        #expect(AppListOrdering.filtered(apps, query: "bo").map(\.name) == ["Font Book"])
        #expect(AppListOrdering.filtered(apps, query: "f").map(\.name) == ["Finder", "Font Book", "Spotify"])
        #expect(AppListOrdering.filtered(apps, query: "  ").count == apps.count)
        #expect(AppListOrdering.filtered(apps, query: "zzz").isEmpty)
    }

    @Test func usingAnAppMovesItToTheFront() {
        #expect(AppListOrdering.noting(3, in: [1, 2, 3]) == [3, 1, 2])
        #expect(AppListOrdering.noting(9, in: [1, 2], limit: 2) == [9, 1])
    }

    @Test func anAppThatOpensUnannouncedIsPickedUp() {
        let key = "test.loupe.menu"
        let before = TargetApp(id: 10, name: "Menu", bundleIdentifier: key, isMenuBarOnly: true)
        let after = TargetApp(id: 11, name: "Menu", bundleIdentifier: key, isMenuBarOnly: true)
        let other = TargetApp(id: 12, name: "TextEdit", bundleIdentifier: "test.loupe.editor")
        let opened = RunningAppChange.opened(11, notesKey: key)

        // None is selected, and it's the one Loupe remembers
        #expect(opened.isMissed(selected: nil, isListed: false, isGone: false, remembered: key))
        // Loupe hasn't noticed that it quit, or a half-written note waits for it
        #expect(opened.isMissed(selected: before, isListed: false, isGone: false, remembered: key))
        #expect(opened.isMissed(selected: before, isListed: false, isGone: true, remembered: key))
        // Loupe has it already, or the person picked another app since
        #expect(!opened.isMissed(selected: after, isListed: true, isGone: false, remembered: key))
        #expect(!opened.isMissed(selected: other, isListed: true, isGone: false, remembered: key))
        // Another app opened
        #expect(!opened.isMissed(selected: nil, isListed: false, isGone: false, remembered: "test.loupe.editor"))
        #expect(!opened.isMissed(selected: nil, isListed: false, isGone: false, remembered: nil))
    }

    @Test func anAppThatQuitsUnannouncedIsLetGo() {
        let app = TargetApp(id: 10, name: "Menu", bundleIdentifier: "test.loupe.menu", isMenuBarOnly: true)

        #expect(RunningAppChange.quit.isMissed(selected: app, isListed: false, isGone: false, remembered: nil))
        // It was another app that quit
        #expect(!RunningAppChange.quit.isMissed(selected: app, isListed: true, isGone: false, remembered: nil))
        // A half-written note waits for it, so it stays selected until it's back
        #expect(!RunningAppChange.quit.isMissed(selected: app, isListed: false, isGone: true, remembered: nil))
        #expect(!RunningAppChange.quit.isMissed(selected: nil, isListed: false, isGone: false, remembered: "test.loupe.menu"))
    }

    @Test func iconIsPulledBackInsideTheDisplay() {
        let display = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let offRight = NSRect(x: 980, y: 400, width: 58, height: 50)
        #expect(FloatingToolbarWindowController.clamped(offRight, into: display).maxX == 992)
        let inside = NSRect(x: 300, y: 300, width: 58, height: 50)
        #expect(FloatingToolbarWindowController.clamped(inside, into: display) == inside)
    }
}
