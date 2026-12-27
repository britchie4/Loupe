import Testing
import AppKit
import SwiftUI
import ApplicationServices
@testable import LoupeFeature

/// The note window's plain-language names, status label, and user replies
@MainActor
struct NoteWindowTests {

    private func element() -> AXElementInfo {
        AXElementInfo(
            role: "AXPopUpButton",
            identifier: nil,
            title: nil,
            value: "Regular",
            frame: CGRect(x: 120, y: 140, width: 80, height: 22),
            hierarchyPath: [],
            element: AXUIElementCreateSystemWide(),
            siblings: [],
            windowFrame: nil
        )
    }

    private func note(status: NoteStatus, replies: [NoteReply] = []) -> Annotation {
        Annotation(
            badgeNumber: 1,
            text: "make this bold",
            elementFrame: .zero,
            elementRole: "AXPopUpButton",
            elementIdentifier: nil,
            status: status,
            replies: replies
        )
    }

    // MARK: Names

    @Test func knownRolesGetPlainNames() {
        #expect(ElementKind.name(forRole: "AXPopUpButton") == "Menu")
        #expect(ElementKind.name(forRole: "AXStaticText") == "Text")
        #expect(ElementKind.name(forRole: "AXCheckBox") == "Checkbox")
    }

    @Test func unknownRolesAreSplitIntoWords() {
        #expect(ElementKind.name(forRole: "AXRulerMarker") == "Ruler marker")
        #expect(ElementKind.name(forRole: "AX") == "Element")
    }

    @Test func visibleTextPrefersTitleThenValueAndShortensLongText() {
        #expect(ElementKind.visibleText(title: "Save", value: "x", identifier: "id") == "Save")
        #expect(ElementKind.visibleText(title: " ", value: "Regular", identifier: nil) == "Regular")
        #expect(ElementKind.visibleText(title: nil, value: nil, identifier: nil) == nil)
        let long = String(repeating: "a", count: 60)
        let shortened = ElementKind.visibleText(title: long, value: nil, identifier: nil, limit: 40)
        #expect(shortened?.count == 40)
        #expect(shortened?.hasSuffix("…") == true)
        #expect(ElementKind.visibleText(title: "First line\nSecond", value: nil, identifier: nil) == "First line")
    }

    @Test func headerReadsInPlainLanguage() {
        let summary = NoteElementSummary(element: element(), appName: "TextEdit")
        #expect(summary.kindLine == "Menu in TextEdit")
        #expect(summary.nameLine == "\u{201C}Regular\u{201D}")
        #expect(summary.details.first?.label == "Role")
    }

    @Test func everyPlaceUsesTheSamePlainName() {
        let info = element()
        #expect(info.displayLabel(style: .humanized) == "Menu \u{201C}Regular\u{201D}")
        #expect(info.displayLabel(style: .technical) == "AXPopUpButton")
        #expect(ElementKind.label(role: "AXButton", title: nil, value: nil, identifier: nil) == "Button")
    }

    @Test func systemMadeIdentifiersAreHidden() {
        #expect(ElementKind.isReadableIdentifier("First Text View"))
        #expect(!ElementKind.isReadableIdentifier("_NS:31"))
        #expect(!ElementKind.isReadableIdentifier("12345"))
        #expect(!ElementKind.isReadableIdentifier("6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        #expect(ElementKind.visibleText(title: nil, value: "", identifier: "_NS:8") == nil)
        #expect(ElementKind.visibleText(title: nil, value: "", identifier: "First Text View") == "First Text View")
    }

    // MARK: Coming back from another app

    @Test func aNoteThatComesBackIsWhereItWasIfThatStillShows() {
        let screen = NSRect(x: 0, y: 0, width: 1470, height: 923)
        let note = NSRect(x: 900, y: 300, width: 340, height: 220)
        #expect(AnnotationPopoverController.moved(note, onto: screen) == note)
    }

    @Test func aNoteFromADisplayThatIsGoneComesBackOnTheOneThatIsLeft() {
        let screen = NSRect(x: 0, y: 0, width: 1470, height: 923)
        let onTheRight = NSRect(x: 2_600, y: 1_100, width: 340, height: 220)
        #expect(AnnotationPopoverController.moved(onTheRight, onto: screen) == NSRect(x: 1_130, y: 703, width: 340, height: 220))
        let onTheLeft = NSRect(x: -1_800, y: -400, width: 340, height: 220)
        #expect(AnnotationPopoverController.moved(onTheLeft, onto: screen) == NSRect(x: 0, y: 0, width: 340, height: 220))
    }

    // MARK: Getting taller and shorter

    private static let screen = NSRect(x: 0, y: 0, width: 1470, height: 923)

    /// The window after its note gets each of these heights in turn
    private func windows(from start: NSRect, on edge: NSRectEdge, heights: [CGFloat]) -> [(frame: NSRect, keepsBottomEdge: Bool)] {
        var steps = [(frame: start, keepsBottomEdge: edge == .minY)]
        for height in heights {
            let last = steps[steps.count - 1]
            steps.append(AnnotationPopoverController.resized(
                last.frame, to: NSSize(width: 340, height: height), on: edge, keepsBottomEdge: last.keepsBottomEdge, in: Self.screen
            ))
        }
        return Array(steps.dropFirst())
    }

    @Test func aWindowAboveWhatTheNoteIsAboutGrowsUpward() {
        // The bottom stays in place, or the window would come down over what the note is about
        let short = NSRect(x: 100, y: 300, width: 340, height: 140)
        let steps = windows(from: short, on: .minY, heights: [260, 140])
        #expect(steps.map(\.frame) == [NSRect(x: 100, y: 300, width: 340, height: 260), short])
        #expect(steps.map(\.keepsBottomEdge) == [true, true])
    }

    @Test(arguments: [NSRectEdge.minX, .maxX, .maxY])
    func aWindowBesideOrBelowGrowsDownward(on edge: NSRectEdge) {
        let short = NSRect(x: 100, y: 300, width: 340, height: 140)
        let steps = windows(from: short, on: edge, heights: [260, 140])
        #expect(steps.map(\.frame) == [NSRect(x: 100, y: 180, width: 340, height: 260), short])
        #expect(steps.map(\.keepsBottomEdge) == [false, false])
    }

    @Test(arguments: [0, 50] as [CGFloat])
    func aWindowBesideGrowsUpwardWithoutRoomBelow(room: CGFloat) {
        // Only one edge moves, so nothing in the note jumps, and it goes back to where it was
        let short = NSRect(x: 100, y: room, width: 340, height: 140)
        let steps = windows(from: short, on: .maxX, heights: [260, 140])
        #expect(steps.map(\.frame) == [NSRect(x: 100, y: room, width: 340, height: 260), short])
        #expect(steps.map(\.keepsBottomEdge) == [true, true])
        // With room again, it grows downward
        let line = windows(from: short, on: .maxX, heights: [140 + room])
        #expect(line.map(\.frame.maxY) == [short.maxY])
    }

    @Test func aWindowBelowCoversAsLittleAsItCan() {
        // What the note is about is right above it, so it only goes up as far as it has to
        let short = NSRect(x: 100, y: 50, width: 340, height: 140)
        #expect(windows(from: short, on: .maxY, heights: [260]).map(\.frame) == [NSRect(x: 100, y: 0, width: 340, height: 260)])
    }

    @Test(arguments: [NSRectEdge.minX, .maxX, .minY, .maxY])
    func aWindowStaysOnScreen(on edge: NSRectEdge) {
        for y in [0, 100, 400, 783] as [CGFloat] {
            let start = NSRect(x: 100, y: y, width: 340, height: 140)
            for step in windows(from: start, on: edge, heights: [260, 900, 300, 316, 140]) {
                #expect(Self.screen.contains(step.frame))
            }
        }
    }

    @Test func aReplyAndTheRoomForItArriveTogether() async throws {
        let controller = AnnotationPopoverController(inspectedApp: 1)
        defer { controller.dismiss(animated: false) }
        let others = NSApplication.shared.windows
        var note = note(status: .pending)
        // Left half-written, so the window stays out of sight
        controller.showNote(
            note,
            forElementFrame: NSRect(x: 100, y: 500, width: 60, height: 28),
            preferredEdge: .maxX,
            summary: NoteElementSummary(element: element(), appName: "TextEdit"),
            unfinished: NoteText(),
            onEdit: { _ in nil },
            onReply: { _ in nil },
            onDelete: {}
        )
        let window = try #require(NSApplication.shared.windows.first { !others.contains($0) })
        try await Task.sleep(for: .milliseconds(100))
        let waiting = window.frame

        note.replies.append(NoteReply(author: .agent, text: "Bold text, or a bold label?"))
        controller.notesDidChange([note])
        // Not a moment later, when the end of the note would already have been drawn cut off
        #expect(window.frame.height > waiting.height + 10)
        #expect(window.frame.maxY == waiting.maxY)
    }

    @Test func addedElementsAndTheRoomForThemArriveTogether() async throws {
        let controller = AnnotationPopoverController(inspectedApp: 1)
        defer { controller.dismiss(animated: false) }
        let others = NSApplication.shared.windows
        controller.showNote(
            note(status: .pending),
            forElementFrame: NSRect(x: 100, y: 500, width: 60, height: 28),
            preferredEdge: .maxX,
            summary: NoteElementSummary(element: element(), appName: "TextEdit"),
            unfinished: NoteText(),
            onEdit: { _ in nil },
            onReply: { _ in nil },
            onDelete: {}
        )
        let window = try #require(NSApplication.shared.windows.first { !others.contains($0) })
        try await Task.sleep(for: .milliseconds(100))
        let waiting = window.frame

        // Enough of them to need more than one line
        let elements = (0..<6).map { _ in NoteElement(element()) }
        controller.elementsDidChange(NoteElementSummary(elements: elements, appName: "TextEdit"))
        let grown = window.frame
        #expect(grown.height > waiting.height + 50)
        try await Task.sleep(for: .milliseconds(400))
        #expect(window.frame == grown)
    }

    @Test func elementNamesTakeTheHeightTheyNeedUpToALimit() {
        func height(_ names: [String]) -> CGFloat {
            let elements = names.map { NoteElementSummary.Element(id: UUID(), name: $0) }
            let chips = ElementChips(elements: elements, missingIDs: [], onRemove: { _ in }, onPointAt: { _ in })
            return NSHostingView(rootView: chips.frame(width: 312)).fittingSize.height
        }
        let long = "A name so long that it takes a whole line to itself, shortened to fit"
        #expect(height(["Save"]) == 26)
        #expect(height([long, long]) == 58)
        #expect(height(Array(repeating: long, count: 8)) == 186)
    }

    @Test func aWindowThatDoesNotGetTheKeyboardAsksOnce() {
        let window = PopoverPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 220), styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
        var asked = 0
        window.onFirstKey = { [unowned window] in
            asked += 1
            // What macOS does while the Mac is locked: it says yes, but the window hasn't got it
            window.becomeKey()
        }
        window.becomeKey()
        #expect(asked == 1)
    }

    @Test func aNoteThatIsOutOfSightStaysThereUntilThePersonComesBack() {
        let note = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 220), styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
        ScreenSurroundings(note: note).giveNoteKeyboard()
        #expect(!note.isVisible)
    }

    // MARK: Status label

    @Test func statusLabelSaysWhatTheNoteNeeds() {
        #expect(NoteAttention(note: note(status: .pending)) == .waiting)
        #expect(NoteAttention(note: note(status: .seen)) == .agentWorking)
        #expect(NoteAttention(note: note(status: .done)) == .done)
        #expect(NoteAttention(note: note(status: .dismissed)) == .dismissed)

        let question = note(status: .pending, replies: [NoteReply(author: .agent, text: "Bold text, or a bold label?")])
        #expect(NoteAttention(note: question) == .questionForYou)
        #expect(NoteAttention(note: question).focusesReply)

        let update = note(status: .seen, replies: [NoteReply(author: .agent, text: "Working on it.")])
        #expect(NoteAttention(note: update) == .agentReplied)

        let answered = note(status: .pending, replies: [
            NoteReply(author: .agent, text: "Which one?"),
            NoteReply(author: .user, text: "The text")
        ])
        #expect(NoteAttention(note: answered) == .waiting)
    }

    // MARK: Replies

    @Test func userReplyReopensTheNote() throws {
        let store = AnnotationStore(fileURL: nil)
        store.selectApp(key: "com.apple.TextEdit")
        let added = store.addAnnotation(text: "rename this", for: element(), appName: "TextEdit", bundleIdentifier: "com.apple.TextEdit")
        store.setStatus(id: added.id, to: .done, message: "Renamed it")

        let updated = try #require(store.addUserReply(id: added.id, text: "  Use Draft instead  "))
        #expect(updated.status == .pending)
        #expect(updated.replies.last?.author == .user)
        #expect(updated.replies.last?.text == "Use Draft instead")
    }

    @Test func blankUserReplyChangesNothing() throws {
        let store = AnnotationStore(fileURL: nil)
        store.selectApp(key: "com.apple.TextEdit")
        let added = store.addAnnotation(text: "rename this", for: element(), appName: "TextEdit", bundleIdentifier: "com.apple.TextEdit")
        store.setStatus(id: added.id, to: .done)

        let unchanged = try #require(store.addUserReply(id: added.id, text: "   "))
        #expect(unchanged.status == .done)
        #expect(unchanged.replies.isEmpty)
    }
}

/// The count behind the menu bar's coral dot
@MainActor
struct QuestionsForYouTests {
    private func element() -> AXElementInfo {
        AXElementInfo(role: "AXButton", identifier: nil, title: "Save", value: nil,
                      frame: .zero, hierarchyPath: [], element: AXUIElementCreateSystemWide(),
                      siblings: [], windowFrame: nil)
    }

    @Test func countsUnansweredAgentQuestionsAcrossApps() throws {
        let store = AnnotationStore(fileURL: nil)
        #expect(store.questionsForYou == 0)

        let a = store.addAnnotation(text: "rename", for: element(), appName: "TextEdit", bundleIdentifier: "com.apple.TextEdit")
        let b = store.addAnnotation(text: "bigger", for: element(), appName: "Notes", bundleIdentifier: "com.apple.Notes")
        store.addReply(id: a.id, text: "Rename to what?", author: .agent)
        store.addReply(id: b.id, text: "Bold or larger?", author: .agent)
        #expect(store.questionsForYou == 2)

        store.addUserReply(id: a.id, text: "Draft")
        #expect(store.questionsForYou == 1)

        store.setStatus(id: b.id, to: .done, message: "Made it bold.")
        #expect(store.questionsForYou == 0)
    }

    @Test func menuBarGlyphIsATemplateImage() {
        let image = MenuBarIcon.image(leavingRoomForDot: true)
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: 18, height: 18))
    }
}
