import Testing
import Foundation
import ApplicationServices
@testable import LoupeFeature

/// What a box dragged over a window catches
struct BoxSelectionTests {

    /// A window's contents, built the way `WindowScan` fills them in
    private struct Window {
        var contents = WindowContents()

        mutating func add(_ role: String, _ words: String? = nil, _ frame: CGRect, visible: CGRect? = nil, row: Int? = nil) {
            contents.add { id in
                WindowContents.Item(
                    id: id, element: UncheckedElement(element: AXUIElementCreateSystemWide()), role: role,
                    description: role == "AXStaticText" ? nil : words, value: role == "AXStaticText" ? words : nil,
                    frame: frame, visibleFrame: visible ?? frame, row: row
                )
            }
            if let row { contents.didRead(inRow: row, found: 0) }
        }

        /// - Parameter unread: How many things are inside it, each added afterwards with this row
        mutating func addRow(_ frame: CGRect, unread: Int) -> Int {
            contents.addRow(unread: unread) { id in
                WindowContents.Item(
                    id: id, element: UncheckedElement(element: AXUIElementCreateSystemWide()), role: "AXRow",
                    frame: frame, visibleFrame: frame
                )
            }
        }

        func caught(_ box: CGRect) -> [String] {
            contents.caught(by: box).map { $0.role == "AXRow" ? "row: " + $0.textInside.joined(separator: ", ") : $0.description ?? $0.value ?? $0.role }
        }
    }

    // MARK: Touching

    @Test func touchingAnElementCatchesItButBrushingItsEdgeDoesNot() {
        let button = CGRect(x: 100, y: 100, width: 80, height: 24)
        #expect(BoxRules.touches(CGRect(x: 60, y: 60, width: 50, height: 50), button))
        #expect(!BoxRules.touches(CGRect(x: 60, y: 60, width: 42, height: 60), button))
        #expect(!BoxRules.touches(CGRect(x: 0, y: 0, width: 50, height: 50), button))
    }

    @Test func thingsThinnerThanTheTouchCanStillBeCaught() {
        let divider = CGRect(x: 100, y: 100, width: 200, height: 1)
        #expect(BoxRules.touches(CGRect(x: 90, y: 90, width: 50, height: 50), divider))
    }

    @Test func draggingStraightAlongALineOfButtonsCatchesThem() {
        var window = Window()
        window.add("AXButton", "One", CGRect(x: 0, y: 0, width: 50, height: 20))
        window.add("AXButton", "Two", CGRect(x: 60, y: 0, width: 50, height: 20))
        window.add("AXButton", "Three", CGRect(x: 120, y: 0, width: 50, height: 20))
        // No height at all, and dragged right to left
        #expect(window.caught(BoxRules.box(from: CGPoint(x: 130, y: 10), to: CGPoint(x: 40, y: 10))) == ["One", "Two", "Three"])
    }

    // MARK: Catching

    @Test func whatIsCaughtComesInReadingOrder() {
        var window = Window()
        window.add("AXButton", "Bottom", CGRect(x: 0, y: 100, width: 50, height: 20))
        window.add("AXButton", "Right", CGRect(x: 100, y: 2, width: 50, height: 20))
        window.add("AXButton", "Left", CGRect(x: 0, y: 0, width: 50, height: 24))
        window.add("AXButton", "Far away", CGRect(x: 0, y: 500, width: 50, height: 20))
        #expect(window.caught(CGRect(x: -10, y: -10, width: 200, height: 150)) == ["Left", "Right", "Bottom"])
    }

    @Test func boxingEmptySpaceCatchesNothing() {
        var window = Window()
        window.add("AXButton", "Save", CGRect(x: 0, y: 0, width: 50, height: 20))
        #expect(window.caught(CGRect(x: 200, y: 200, width: 100, height: 100)).isEmpty)
    }

    @Test func aBackgroundIsPassedOverWhenSomethingOnItIsCaught() {
        var window = Window()
        window.add("AXImage", "Background", CGRect(x: 0, y: 0, width: 600, height: 400))
        window.add("AXButton", "Save", CGRect(x: 100, y: 100, width: 50, height: 20))
        window.add("AXButton", "Cancel", CGRect(x: 160, y: 100, width: 50, height: 20))
        #expect(window.caught(CGRect(x: 90, y: 90, width: 150, height: 50)) == ["Save", "Cancel"])
        // On its own, it's what the box is about
        #expect(window.caught(CGRect(x: 300, y: 300, width: 50, height: 50)) == ["Background"])
    }

    @Test func onlyThePartThatIsShowingCounts() {
        var window = Window()
        window.add("AXImage", "Half scrolled away", CGRect(x: 0, y: -100, width: 100, height: 200), visible: CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(window.caught(CGRect(x: 10, y: -60, width: 20, height: 40)).isEmpty)
        #expect(window.caught(CGRect(x: 10, y: 60, width: 200, height: 80)) == ["Half scrolled away"])
    }

    // MARK: List rows

    @Test func everythingInARowIsTheRow() {
        var window = Window()
        for (index, name) in ["Tent", "Stove"].enumerated() {
            let top = CGFloat(index) * 30
            let row = window.addRow(CGRect(x: 0, y: top, width: 300, height: 30), unread: 3)
            window.add("AXDisclosureTriangle", nil, CGRect(x: 0, y: top + 10, width: 10, height: 10), row: row)
            window.add("AXStaticText", name, CGRect(x: 20, y: top + 8, width: 80, height: 14), row: row)
            window.add("AXButton", "Edit", CGRect(x: 250, y: top + 5, width: 40, height: 20), row: row)
        }
        // Across both rows, without the arrows that open them
        #expect(window.caught(CGRect(x: 15, y: 2, width: 260, height: 50)) == ["row: Tent, Edit", "row: Stove, Edit"])
        // Just the names
        #expect(window.caught(CGRect(x: 15, y: 2, width: 100, height: 50)) == ["Tent", "Stove"])
    }

    @Test func aBoxAcrossSeveralRowsPicksRowsEvenWhereItCoversPartOfOne() {
        var window = Window()
        for (index, name) in ["Tent", "Stove", "Lantern"].enumerated() {
            let top = CGFloat(index) * 40
            let row = window.addRow(CGRect(x: 0, y: top, width: 300, height: 40), unread: 3)
            window.add("AXStaticText", name, CGRect(x: 20, y: top + 4, width: 80, height: 14), row: row)
            window.add("AXStaticText", "Packed by Sam", CGRect(x: 20, y: top + 20, width: 80, height: 14), row: row)
            window.add("AXButton", "Edit", CGRect(x: 250, y: top + 10, width: 40, height: 20), row: row)
        }
        // From below the first row's name to above the last row's second line
        #expect(window.caught(CGRect(x: 10, y: 20, width: 270, height: 78)).map { $0.prefix(9) } == ["row: Tent", "row: Stov", "row: Lant"])
        // Within one row, the box is picking what's in it
        #expect(window.caught(CGRect(x: 10, y: 2, width: 270, height: 15)) == ["Tent", "Edit"])
        // Not reaching the buttons, it's picking the names in a column
        #expect(window.caught(CGRect(x: 10, y: 2, width: 100, height: 50)) == ["Tent", "Packed by Sam", "Stove"])
    }

    @Test func aRowStillBeingReadIsNotCaughtYet() {
        var window = Window()
        let row = window.addRow(CGRect(x: 0, y: 0, width: 300, height: 30), unread: 2)
        window.add("AXStaticText", "Tent", CGRect(x: 20, y: 8, width: 80, height: 14), row: row)
        let box = CGRect(x: 0, y: 0, width: 300, height: 30)
        #expect(window.caught(box) == ["Tent"])
        window.add("AXButton", "Edit", CGRect(x: 250, y: 5, width: 40, height: 20), row: row)
        #expect(window.caught(box) == ["row: Tent, Edit"])
    }

    @Test func aRowIsKnownByItsWords() {
        func piece(_ role: String, _ words: String, x: CGFloat) -> RowText.Piece {
            RowText.Piece(
                role: role, description: role == "AXStaticText" ? nil : words, value: role == "AXStaticText" ? words : "1",
                frame: CGRect(x: x, y: 0, width: 10, height: 10)
            )
        }
        let star = piece("AXImage", "Favorite", x: 0)
        // Left to right, the picture left out, a checkbox by its name rather than its state
        #expect(RowText.words(in: [piece("AXStaticText", "Sam", x: 60), star, piece("AXCheckBox", "Packed", x: 30)]) == ["Packed", "Sam"])
        #expect(RowText.words(in: [star]) == ["Favorite"])
        #expect(RowText.words(in: (0..<9).map { piece("AXStaticText", "\($0)", x: CGFloat($0) * 20) }).count == RowText.limit)
    }
}

/// Adding elements to a new note and taking them off again
@MainActor
struct NoteSelectionTests {

    /// Elements are told apart by what they refer to, so each needs its own
    private func element(_ number: Int32) -> UncheckedElement {
        UncheckedElement(element: AXUIElementCreateApplication(90_000 + number))
    }

    private func pick(_ number: Int32, _ frame: CGRect) -> PickedElement { pick(number, "AXButton", frame) }

    private func pick(_ number: Int32, _ role: String, _ frame: CGRect) -> PickedElement {
        PickedElement(
            WindowContents.Item(id: 0, element: element(number), role: role, description: "\(number)", frame: frame, visibleFrame: frame),
            windowFrame: nil
        )
    }

    private func numbers(_ elements: [PickedElement]) -> [String] { elements.compactMap(\.details.description) }

    /// As if everything had been read
    private func details(of picked: [PickedElement]) -> AccessibilityInspector.NoteDetails {
        AccessibilityInspector.NoteDetails(
            elements: Dictionary(uniqueKeysWithValues: picked.map { item in
                (item.id, NoteElement(
                    id: item.id, role: item.details.role, description: item.details.description,
                    frame: item.details.frame, allAttributes: ["AXEnabled": "true"]
                ))
            }),
            windowTitle: "Weekend Planner"
        )
    }

    private func makeSelection() -> NoteSelection { NoteSelection { self.details(of: $0) } }

    @Test func nothingIsPickedTwice() {
        let one = pick(1, CGRect(x: 0, y: 0, width: 50, height: 20))
        let two = pick(2, CGRect(x: 60, y: 0, width: 50, height: 20))
        let oneAgain = pick(1, CGRect(x: 0, y: 0, width: 50, height: 20))
        let picked = NoteSelection.adding([oneAgain, two], to: [one])
        #expect(picked.map(\.id) == [one.id, two.id])
    }

    @Test func aRowStandsForEverythingInIt() {
        let row = pick(1, "AXRow", CGRect(x: 0, y: 0, width: 300, height: 30))
        let label = pick(2, "AXStaticText", CGRect(x: 20, y: 8, width: 80, height: 14))
        let elsewhere = pick(3, CGRect(x: 0, y: 100, width: 50, height: 20))
        #expect(numbers(NoteSelection.adding([row], to: [label, elsewhere])) == ["1", "3"])
        #expect(numbers(NoteSelection.adding([label], to: [row])) == ["1"])
    }

    @Test func clickingAPickedElementFindsTheSmallestOne() {
        let selection = makeSelection()
        selection.add([
            pick(1, "AXImage", CGRect(x: 0, y: 0, width: 300, height: 200)),
            pick(2, CGRect(x: 100, y: 100, width: 50, height: 20)),
        ])
        #expect(selection.element(at: CGPoint(x: 110, y: 110))?.details.description == "2")
        #expect(selection.element(at: CGPoint(x: 10, y: 10))?.details.description == "1")
        #expect(selection.element(at: CGPoint(x: 400, y: 10)) == nil)
    }

    @Test func theNoteKeepsFullDetailsOfWhatIsStillPicked() async throws {
        let selection = makeSelection()
        let one = pick(1, CGRect(x: 0, y: 0, width: 50, height: 20))
        let two = pick(2, CGRect(x: 60, y: 0, width: 50, height: 20))
        selection.add([one, two])
        selection.add([pick(3, CGRect(x: 120, y: 0, width: 50, height: 20))])
        selection.remove(two.id)

        let elements = await selection.finished()
        #expect(elements.map(\.description) == ["1", "3"])
        #expect(elements.allSatisfy { $0.allAttributes == ["AXEnabled": "true"] })
        #expect(selection.windowTitle == "Weekend Planner")
    }

    @Test func whatABusyAppLeftOutIsReadAgain() async {
        var asked: [[String]] = []
        let selection = NoteSelection { picked in
            asked.append(self.numbers(picked))
            guard asked.count == 1 else { return self.details(of: picked) }
            // It stopped answering after the first element
            var part = self.details(of: Array(picked.prefix(1)))
            part.isCutShort = true
            return part
        }
        selection.add((1...3).map { pick($0, CGRect(x: CGFloat($0) * 60, y: 0, width: 50, height: 20)) })
        let elements = await selection.finished()
        #expect(asked == [["1", "2", "3"], ["2", "3"]])
        #expect(elements.map(\.description) == ["1", "2", "3"])
        #expect(elements.allSatisfy { $0.allAttributes == ["AXEnabled": "true"] })
    }

    @Test func anElementThatIsGoneKeepsWhatTheBoxKnew() async {
        var reads = 0
        let selection = NoteSelection { _ in
            reads += 1
            return AccessibilityInspector.NoteDetails()
        }
        selection.add([pick(1, CGRect(x: 0, y: 0, width: 50, height: 20))])
        #expect(await selection.finished().map(\.description) == ["1"])
        #expect(reads == 1)
    }

    @Test func picksMoveWithTheWindow() {
        let selection = makeSelection()
        selection.add([pick(1, CGRect(x: 100, y: 100, width: 50, height: 20))])
        selection.windowDidMove(from: CGRect(x: 0, y: 0, width: 800, height: 600), to: CGRect(x: 30, y: -10, width: 800, height: 600))
        #expect(selection.area == CGRect(x: 130, y: 90, width: 50, height: 20))
    }

    @Test func bothCommandAndShiftAdd() {
        #expect(OverlayWindowController.isAddKey(.command))
        #expect(OverlayWindowController.isAddKey([.shift, .capsLock]))
        #expect(!OverlayWindowController.isAddKey([.option, .control]))
        #expect(!OverlayWindowController.isAddKey([]))
    }
}
