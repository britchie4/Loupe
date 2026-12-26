import Testing
import AppKit
@preconcurrency import ApplicationServices
@testable import LoupeFeature

/// What's lost if a note window closes now
struct NoteTextTests {

    @Test func onlyWordsCountAsTyped() {
        #expect(!NoteText().isUnsaved(comparedTo: nil))
        #expect(!NoteText(newNote: " \n ", reply: "  ").isUnsaved(comparedTo: "Make it blue"))
        #expect(NoteText(newNote: "Make it").isUnsaved(comparedTo: nil))
        #expect(NoteText(reply: "The other one").isUnsaved(comparedTo: "Make it blue"))
    }

    @Test func anEditCountsOnceItChangesSomething() {
        #expect(!NoteText(edit: "Make it blue").isUnsaved(comparedTo: "Make it blue"))
        #expect(NoteText(edit: "Make it green").isUnsaved(comparedTo: "Make it blue"))
        // Everything deleted, to write it again
        #expect(NoteText(edit: "").isUnsaved(comparedTo: "Make it blue"))
    }
}

/// The app these tests review
private enum Planner {
    static let key = "com.example.planner"
    static let window = CGRect(x: 100, y: 100, width: 800, height: 600)

    static func button(_ name: String, x: CGFloat) -> NoteElement {
        NoteElement(
            role: "AXButton",
            identifier: name.lowercased(),
            title: name,
            frame: CGRect(x: x, y: 200, width: 60, height: 24),
            windowFrame: window,
            hierarchyPath: [HierarchyNode(role: "AXWindow", title: "Planner"), HierarchyNode(role: "AXButton", title: name)]
        )
    }

    static let share = button("Share", x: 200)
    static let archive = button("Archive", x: 300)

    /// A new note about two buttons, stopped in the middle of a sentence
    static let draft = NoteDraft(
        text: NoteText(newNote: "Make these the same", field: .newNote),
        elements: [share, archive],
        windowTitle: "Planner"
    )

    /// - Parameter pid: No app runs under these, so nothing on this Mac is touched
    static func app(pid: pid_t = 9_999_001) -> TargetApp {
        TargetApp(id: pid, name: "Planner", bundleIdentifier: key, icon: nil)
    }
}

/// Where half-written notes are kept
@MainActor
struct NoteDraftStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { folder.appendingPathComponent("Drafts.json") }

    @Test func aHalfWrittenNoteSurvivesARelaunch() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NoteDraftStore(fileURL: file)
        store.keep(Planner.draft, for: Planner.key)
        store.saveNow()

        #expect(NoteDraftStore(fileURL: file).draft(for: Planner.key) == Planner.draft)
    }

    @Test func itIsAlreadySavedIfLoupeCrashes() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NoteDraftStore(fileURL: file)
        store.keep(Planner.draft, for: Planner.key)

        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(NoteDraftStore(fileURL: file).draft(for: Planner.key) == Planner.draft)
    }

    @Test func nothingIsLeftBehindOnceTheNoteIsAddedOrCancelled() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NoteDraftStore(fileURL: file)
        store.keep(Planner.draft, for: Planner.key)
        store.saveNow()

        store.keep(nil, for: Planner.key)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // Nor is it saved after all, a moment later
        store.saveNow()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func eachAppHasItsOwn() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let reply = NoteDraft(text: NoteText(reply: "The other one"), noteID: UUID())
        let store = NoteDraftStore(fileURL: file)
        store.keep(Planner.draft, for: Planner.key)
        store.keep(reply, for: "com.example.mail")
        store.keep(nil, for: Planner.key)

        let relaunched = NoteDraftStore(fileURL: file)
        #expect(relaunched.draft(for: Planner.key) == nil)
        #expect(relaunched.draft(for: "com.example.mail") == reply)
    }

    @Test func aFileThatCannotBeReadIsMovedAside() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a draft".utf8).write(to: file)

        let store = NoteDraftStore(fileURL: file)
        #expect(store.draft(for: Planner.key) == nil)
        store.keep(Planner.draft, for: Planner.key)
        store.saveNow()
        #expect(NoteDraftStore(fileURL: file).draft(for: Planner.key) == Planner.draft)
        let aside = folder.appendingPathComponent("Drafts.unreadable.json")
        #expect(try String(contentsOf: aside, encoding: .utf8) == "not a draft")
    }
}

/// What a note is about after its app has been closed and opened again
@MainActor
struct ReopenedNoteTests {
    private let selection = NoteSelection(draft: Planner.draft) { _ in .init() }
    /// The window opened further down and to the right
    private let window = Planner.window.offsetBy(dx: 40, dy: 30)

    private func found(_ element: NoteElement, at frame: CGRect) {
        selection.didLook(for: element.id, NoteElementLocation(frame: frame, windowOrigin: window.origin), currentWindowFrame: window)
    }

    private func notFound(_ element: NoteElement) {
        selection.didLook(for: element.id, NoteElementLocation(frame: element.frame, windowOrigin: Planner.window.origin, isMissing: true), currentWindowFrame: window)
    }

    @Test func itIsAboutTheSameElements() {
        #expect(selection.elements.map(\.details) == Planner.draft.elements)
        #expect(selection.windowTitle == "Planner")
        #expect(selection.elementsToFind.map(\.id) == Planner.draft.elements.map(\.id))
    }

    @Test func elementsThatMovedAreSavedWhereTheyAreNow() async {
        let moved = CGRect(x: 500, y: 420, width: 80, height: 24)
        found(Planner.share, at: moved)
        #expect(selection.element(at: CGPoint(x: 540, y: 430))?.id == Planner.share.id)

        let saved = await selection.finished()
        #expect(saved.first { $0.id == Planner.share.id }?.frame == moved)
        #expect(saved.first { $0.id == Planner.share.id }?.windowFrame?.origin == window.origin)
        #expect(saved.first { $0.id == Planner.archive.id } == Planner.archive)
    }

    @Test func theNoteGoesBesideWhatIsStillThere() {
        let moved = CGRect(x: 500, y: 420, width: 80, height: 24)
        found(Planner.share, at: moved)
        // It takes a few looks before something counts as gone
        #expect(selection.area(leavingOut: [Planner.archive.id]) == moved)
        notFound(Planner.archive)
        #expect(selection.area == moved)
        #expect(selection.element(at: CGPoint(x: 330, y: 210)) == nil)

        // With nothing left, it stays where they were last seen in the window
        notFound(Planner.share)
        #expect(selection.area == Planner.share.frame.union(Planner.archive.frame).offsetBy(dx: 40, dy: 30))
    }

    @Test func clickingOneAgainDoesNotAddItTwice() {
        let moved = CGRect(x: 500, y: 420, width: 80, height: 24)
        found(Planner.share, at: moved)
        func pick(_ frame: CGRect, role: String = "AXButton") -> PickedElement {
            PickedElement(AXElementInfo(
                role: role, identifier: nil, title: nil, value: nil, frame: frame,
                hierarchyPath: [], element: AXUIElementCreateSystemWide(), windowFrame: window
            ))
        }
        selection.add([pick(moved)])
        #expect(selection.elements.count == 2)
        // The words on the button and the button next to it are something else
        selection.add([pick(moved, role: "AXStaticText"), pick(moved.offsetBy(dx: 90, dy: 0))])
        #expect(selection.elements.count == 4)
    }

    @Test func whatWasPickedSinceDoesNotHaveToBeFound() {
        let new = PickedElement(AXElementInfo(
            role: "AXButton", identifier: nil, title: "Print", value: nil, frame: CGRect(x: 600, y: 200, width: 60, height: 24),
            hierarchyPath: [], element: AXUIElementCreateSystemWide(), windowFrame: window
        ))
        selection.add([new])
        #expect(selection.elementsToFind.count == 2)
        // Until the app is closed again
        selection.appDidQuit()
        #expect(selection.elementsToFind.count == 3)
    }

    @Test func loupeLooksForThemLikeThoseOfSavedNotes() {
        let store = AnnotationStore(fileURL: nil)
        store.selectApp(key: Planner.key)
        let locator = NoteLocator(store: store)
        let moved = CGRect(x: 500, y: 420, width: 80, height: 24)
        let result = ElementSearchResult(windowOrigin: window.origin, found: [Planner.share.id: moved], notFound: [Planner.archive.id])

        locator.apply(result, missingAfter: 1)
        #expect(locator.locations.isEmpty)

        locator.draftElements = Planner.draft.elements
        locator.apply(result, missingAfter: 1)
        #expect(locator.locations[Planner.share.id]?.frame == moved)
        #expect(locator.isMissing(Planner.archive.id))
        #expect(locator.checkedIDs == [Planner.share.id, Planner.archive.id])
    }
}

/// A half-written note while its app, or Loupe, comes and goes. The note window stays out of sight
/// in these, since the app it waits for isn't running.
@MainActor
struct UnfinishedNoteTests {
    private let drafts = NoteDraftStore(fileURL: nil)
    private let notes = AnnotationStore(fileURL: nil)

    init() {
        _ = NSApplication.shared
        notes.selectApp(key: Planner.key)
    }

    private func inspect(_ app: TargetApp = Planner.app()) -> OverlayWindowController {
        let overlay = OverlayWindowController(
            inspector: AccessibilityInspector(), targetApp: app, annotationStore: notes,
            settings: LoupeSettings(), noteLocator: NoteLocator(store: notes)
        )
        overlay.drafts = drafts
        return overlay
    }

    @Test func itOpensAgainEachTimeThePersonComesBack() {
        drafts.keep(Planner.draft, for: Planner.key)
        for _ in 0..<2 {
            let overlay = inspect()
            #expect(overlay.reopenDraft())
            #expect(overlay.hasUnfinishedNote)
            overlay.close()
            #expect(!overlay.hasUnfinishedNote)
            #expect(drafts.draft(for: Planner.key) == Planner.draft)
        }
    }

    @Test func nothingOpensWithoutOne() {
        drafts.keep(Planner.draft, for: "com.example.mail")
        let overlay = inspect()
        #expect(!overlay.reopenDraft())
        overlay.close()
    }

    @Test func itStaysOpenWhileItsAppIsClosedAndOpenedAgain() {
        drafts.keep(Planner.draft, for: Planner.key)
        let overlay = inspect()
        #expect(overlay.reopenDraft())
        overlay.appDidQuit()
        #expect(overlay.hasUnfinishedNote)
        overlay.appDidReturn(as: Planner.app(pid: 9_999_002))
        #expect(overlay.hasUnfinishedNote)
        overlay.close()
        #expect(drafts.draft(for: Planner.key)?.elements.map(\.id) == Planner.draft.elements.map(\.id))
    }

    @Test func aReplyOpensOnTheNoteItAnswers() {
        let note = notes.addNote("Make it blue", on: Planner.share, appName: "Planner", bundleIdentifier: Planner.key)
        let reply = NoteDraft(text: NoteText(reply: "The other one", field: .reply), noteID: note.id)
        drafts.keep(reply, for: Planner.key)
        let overlay = inspect()
        #expect(overlay.reopenDraft())
        // Out of sight, so an agent's question on it still gets a notification
        #expect(overlay.openNoteID == nil)
        overlay.close()
        #expect(drafts.draft(for: Planner.key) == reply)
    }

    @Test func aNoteOpenedFromANotificationWaitsForIt() async throws {
        let asked = notes.addNote("Make it blue", on: Planner.share, appName: "Planner", bundleIdentifier: Planner.key)
        drafts.keep(Planner.draft, for: Planner.key)
        let overlay = inspect()
        #expect(overlay.reopenDraft())
        overlay.showNote(id: asked.id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(overlay.hasUnfinishedNote)
        overlay.close()
        #expect(drafts.draft(for: Planner.key) == Planner.draft)
    }

    @Test func anAppHasQuitOnceItsProcessEnds() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let app = TargetApp(id: process.processIdentifier, name: "Sleep")
        #expect(!app.hasQuit)
        process.terminate()
        process.waitUntilExit()
        #expect(app.hasQuit)
    }

    @Test func aReplyToADeletedNoteIsDropped() {
        drafts.keep(NoteDraft(text: NoteText(reply: "The other one"), noteID: UUID()), for: Planner.key)
        let overlay = inspect()
        #expect(!overlay.reopenDraft())
        #expect(drafts.draft(for: Planner.key) == nil)
        overlay.close()
    }
}
