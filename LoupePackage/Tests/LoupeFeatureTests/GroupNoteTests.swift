import Testing
import Foundation
import ApplicationServices
@testable import LoupeFeature

/// One note about several elements at once
@MainActor
struct GroupNoteTests {

    private let store = AnnotationStore(fileURL: nil)
    private let window = CGRect(x: 100, y: 100, width: 800, height: 600)

    init() {
        store.selectApp(key: "com.example.planner")
    }

    private func button(_ name: String, x: CGFloat) -> NoteElement {
        NoteElement(
            role: "AXButton",
            identifier: name.lowercased(),
            description: name,
            frame: CGRect(x: x, y: 200, width: 60, height: 24),
            windowFrame: window,
            hierarchyPath: [HierarchyNode(role: "AXWindow", title: "Weekend Planner"), HierarchyNode(role: "AXButton", description: name)],
            siblings: [SiblingInfo(role: "AXStaticText", identifier: nil, title: "Tools for \(name)", relativePosition: .before)],
            allAttributes: ["AXEnabled": name == "Share" ? "true" : "false"]
        )
    }

    private var buttons: [NoteElement] { [button("Share", x: 200), button("Archive", x: 270), button("Delete", x: 340)] }

    @discardableResult
    private func addGroup(_ elements: [NoteElement]? = nil, to store: AnnotationStore? = nil) -> Annotation {
        let elements = elements ?? buttons
        return (store ?? self.store).addNote(
            "Make these the same width", on: elements[0], and: Array(elements.dropFirst()),
            windowTitle: "Weekend Planner", appName: "Weekend Planner", bundleIdentifier: "com.example.planner"
        )
    }

    // MARK: Saving

    @Test func aGroupIsOneNoteWithOneNumber() {
        let note = addGroup()
        #expect(store.annotations.count == 1)
        #expect(note.badgeNumber == 1)
        #expect(note.isGroup)
        #expect(note.elements.map(\.description) == ["Share", "Archive", "Delete"])
        // Its first element goes by the note's own id
        #expect(note.elements[0].id == note.id)
        #expect(store.elementIDs == Set(note.elements.map(\.id)))
    }

    @Test func aGroupSurvivesARelaunch() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/Notes.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let saved = addGroup(to: AnnotationStore(fileURL: file))

        let relaunched = AnnotationStore(fileURL: file)
        let note = try #require(relaunched.note(id: saved.id))
        #expect(note.elements == saved.elements)
        #expect(note.text == "Make these the same width")
    }

    @Test func notesSavedBeforeGroupsStillLoad() throws {
        let data = try JSONEncoder().encode(store.addNote("Bigger", on: button("Share", x: 200)))
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // Keys that didn't exist, and one that no longer does
        json.removeValue(forKey: "otherElements")
        json.removeValue(forKey: "elementTextInside")
        json["regionId"] = UUID().uuidString
        let older = try JSONDecoder().decode(Annotation.self, from: JSONSerialization.data(withJSONObject: json))

        #expect(!older.isGroup)
        #expect(older.elements.map(\.description) == ["Share"])
    }

    // MARK: Names

    @Test func groupsAreNamedByWhatIsInThem() {
        #expect(addGroup().displayLabel == "3 buttons")
        #expect(addGroup().displayLabel(style: .technical) == "3 × AXButton")
        let title = NoteElement(role: "AXStaticText", value: "Camping", frame: .zero)
        #expect([button("Share", x: 0), title].displayLabel(style: .humanized) == "2 elements")
        #expect(ElementKind.groupLabel(roles: ["AXCheckBox", "AXCheckBox"]) == "2 checkboxes")
        #expect(ElementKind.groupLabel(roles: ["AXRow", "AXRow", "AXRow"]) == "3 rows")
        #expect(ElementKind.groupLabel(roles: ["AXStaticText", "AXStaticText"]) == "2 text labels")
        // One element still goes by its own name
        #expect([button("Share", x: 0)].displayLabel(style: .humanized) == "Button \u{201C}Share\u{201D}")
    }

    @Test func aListRowIsNamedByTheWordsInIt() throws {
        let row = NoteElement(role: "AXRow", textInside: ["Tent", "Sam"], frame: .zero)
        #expect(row.visibleText == "Tent")
        // The words are what an agent can search the code for
        #expect(row.searchPatterns.contains { $0.contains("Tent") })
    }

    @Test func theNoteWindowListsEveryElement() {
        let summary = NoteElementSummary(annotation: addGroup())
        #expect(summary.kindLine == "Selected in Weekend Planner")
        #expect(summary.nameLine == "3 buttons")
        #expect(summary.elements.map(\.name) == ["Share", "Archive", "Delete"])
        #expect(summary.details.map(\.label) == ["Button", "Button", "Button"])

        // One element looks the way it always has
        let single = NoteElementSummary(elements: [button("Share", x: 0)], appName: "Weekend Planner")
        #expect(!single.isGroup)
        #expect(single.kindLine == "Button in Weekend Planner")
        #expect(single.nameLine == "\u{201C}Share\u{201D}")
        #expect(single.details.first?.value == "AXButton")
    }

    // MARK: Following the elements

    @Test func eachElementIsFollowedOnItsOwn() {
        let locator = NoteLocator(store: store)
        let note = addGroup()
        let moved = CGRect(x: 500, y: 300, width: 60, height: 24)
        locator.apply(
            ElementSearchResult(
                windowOrigin: window.origin, found: [note.elements[1].id: moved], notFound: [note.elements[2].id], searchedWindows: true
            ),
            missingAfter: 1
        )
        #expect(locator.frame(for: note.elements[0], currentWindowFrame: window) == note.elements[0].frame)
        #expect(locator.frame(for: note.elements[1], currentWindowFrame: window) == moved)
        #expect(locator.isMissing(note.elements[2].id))
        #expect(!locator.isMissing(note.id))
    }

    // MARK: Agents

    private func call(_ name: String, _ arguments: JSONValue = [:]) async throws -> JSONValue {
        let context = AgentLinkTools.Context(
            store: store, inspector: AccessibilityInspector(), selectedApp: { nil }, isInspecting: { false }
        )
        let handler = MCPHandler(tools: AgentLinkTools.make(context: context))
        let request: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": arguments]]
        return try #require(await handler.handle(message: request)?["result"]?["structuredContent"])
    }

    private func list(_ value: JSONValue?) -> [JSONValue] {
        if case .array(let items)? = value { return items }
        return []
    }

    @Test func agentsGetFullDetailsOfEveryElement() async throws {
        let note = addGroup()
        let listed = try #require(list(try await call("list_notes")["notes"]).first)
        #expect(listed["request"] == "Make these the same width")
        #expect(listed["element"] == nil)
        let elements = list(listed["elements"])
        #expect(elements.map { $0["identifier"] } == ["share", "archive", "delete"])
        for (element, noted) in zip(elements, note.elements) {
            #expect(element["location"]?.stringValue == noted.aiLocationString)
            #expect(list(element["searchPatterns"]).count == noted.searchPatterns.count)
            #expect(element["screenText"]?["description"]?.stringValue == noted.description)
            #expect(list(element["screenText"]?["nearby"]).count == 1)
            #expect(element["screenText"]?["allAttributes"] == nil)
        }

        let full = list(try await call("get_note", ["number": 1])["note"]?["elements"])
        #expect(full.map { $0["screenText"]?["allAttributes"]?["AXEnabled"] } == ["true", "false", "false"])
    }

    @Test func agentsSeeWhichElementsAreOnScreen() {
        let note = addGroup()
        let json = AgentLinkTools.noteJSON(note, locations: [
            note.elements[0].id: NoteElementLocation(frame: note.elements[0].frame, windowOrigin: nil),
            note.elements[1].id: NoteElementLocation(frame: note.elements[1].frame, windowOrigin: nil, isMissing: true),
        ])
        let elements = list(json["elements"])
        #expect(elements[0]["onScreenNow"]?["found"] == true)
        #expect(elements[1]["onScreenNow"]?["found"] == false)
        #expect(elements[2]["onScreenNow"] == .null)
    }

    @Test func oneElementLooksTheSameToAgentsAsBefore() {
        let json = AgentLinkTools.noteJSON(store.addNote("Bigger", on: button("Share", x: 200), windowTitle: "Weekend Planner"))
        #expect(json["elements"] == nil)
        #expect(Set(json["element"]?.objectValue?.keys.map { $0 } ?? []) == [
            "role", "subrole", "identifier", "frameWhenNoted", "onScreenNow", "location", "searchPatterns",
        ])
        #expect(Set(json["screenText"]?.objectValue?.keys.map { $0 } ?? []) == ["title", "description", "value", "windowTitle", "nearby"])
    }

    // MARK: Copy

    private func copied(_ format: OutputFormat) -> String {
        let settings = LoupeSettings()
        let before = settings.outputFormat
        defer { settings.outputFormat = before }
        settings.outputFormat = format
        return FeedbackOutputGenerator().generateMarkdown(
            annotations: store.annotations, appName: "Weekend Planner", bundleIdentifier: nil, windowTitle: nil, settings: settings
        )
    }

    @Test func copyDescribesEveryElementUnderOneNote() {
        addGroup()
        let text = copied(.detailed)
        #expect(text.components(separatedBy: "**Feedback:** Make these the same width").count == 2)
        #expect(text.contains("### 1. 3 × AXButton"))
        #expect(text.components(separatedBy: "**Window:** Weekend Planner").count == 2)
        for name in ["Share", "Archive", "Delete"] {
            #expect(text.contains("**Identifier:** \(name.lowercased())"))
            #expect(text.contains("Tools for \(name)"))
        }
        #expect(!text.contains("**Frame:**"))

        let forensic = copied(.forensic)
        #expect(forensic.components(separatedBy: "**Frame:**").count == 4)
        #expect(forensic.components(separatedBy: "AXEnabled").count == 4)
    }
}

/// Where a note's number and the box around what it's about go, and which side its window opens on
struct GroupBadgeTests {

    private let overlay = CGSize(width: 900, height: 600)
    private var window: CGRect { CGRect(origin: .zero, size: overlay) }

    private func number(on frames: [CGRect], stacked: Bool = false) -> CGPoint {
        OverlayWindowController.badgePosition(on: frames.map { (frame: $0, isStacked: stacked) }, in: overlay)
    }

    private func box(around frames: [CGRect]) -> CGRect? {
        OverlayWindowController.selectionBox(around: frames, in: overlay)
    }

    @Test func theNumberSitsOnTheCorner() throws {
        let button = CGRect(x: 100, y: 200, width: 90, height: 24)
        let box = try #require(box(around: [button]))
        #expect(number(on: [button]) == CGPoint(x: box.maxX, y: box.minY))
        // A line of text ends right at its edge, so there the number starts where the words stop
        #expect(number(on: [CGRect(x: 100, y: 200, width: 140, height: 16)]).x - 10 >= 240)
        // Rows and menu items touch the next one, so there all of it stays inside
        for height in [22.0, 40, 90] {
            let row = CGRect(x: 100, y: 200, width: 500, height: height)
            let number = number(on: [row], stacked: true)
            #expect(number.x == 590)
            #expect(number.y - 10 >= row.minY && number.y + 10 <= row.maxY)
        }
    }

    @Test func whatFillsATableCellCountsAsPartOfTheTable() {
        func element(_ role: String, in parent: String?) -> NoteElement {
            let path = [parent, role].compactMap { $0 }.map { HierarchyNode(role: $0) }
            return NoteElement(role: role, frame: .zero, hierarchyPath: path)
        }
        #expect(element("AXRow", in: "AXTable").isStacked)
        #expect(element("AXCell", in: "AXRow").isStacked)
        #expect(element("AXGroup", in: "AXCell").isStacked)
        #expect(!element("AXGroup", in: "AXWindow").isStacked)
        #expect(!element("AXGroup", in: nil).isStacked)
        // Words and buttons in a cell have room around them
        #expect(!element("AXStaticText", in: "AXCell").isStacked)
        #expect(!element("AXButton", in: "AXCell").isStacked)
    }

    @Test func aGroupsNumberSitsOnOneOfItsElements() {
        // Side by side: the last one, which is where the corner of the box is
        let buttons = [CGRect(x: 640, y: 361, width: 60, height: 22), CGRect(x: 710, y: 358, width: 70, height: 28), CGRect(x: 790, y: 360, width: 86, height: 24)]
        #expect(number(on: buttons) == CGPoint(x: 878, y: 358))
        // Spread around, the box's corner is at (651, 364), over nothing the note is about
        let spread = [CGRect(x: 180, y: 364, width: 145, height: 16), CGRect(x: 180, y: 400, width: 140, height: 24), CGRect(x: 623, y: 404, width: 28, height: 16)]
        #expect(number(on: spread) == CGPoint(x: 661, y: 402))
    }

    @Test func allOfTheNumberShows() {
        // A toolbar button against the top, one against the right edge, a row as wide as the window
        // and one that's partly scrolled away
        let edges = [
            CGRect(x: 820, y: 4, width: 36, height: 36), CGRect(x: 860, y: 300, width: 40, height: 30),
            CGRect(x: 0, y: 570, width: 900, height: 30), CGRect(x: 300, y: -30, width: 200, height: 60),
        ]
        for element in edges {
            for stacked in [false, true] {
                let whole = CGRect(origin: number(on: [element], stacked: stacked), size: .zero).insetBy(dx: -13, dy: -13)
                #expect(window.contains(whole), "\(element)")
            }
        }
        // Scrolled out of view altogether, it shouldn't turn up at the edge as if it were there
        for hidden in [CGRect(x: 300, y: -90, width: 200, height: 60), CGRect(x: 950, y: 200, width: 60, height: 30)] {
            #expect(!window.contains(number(on: [hidden])))
        }
        // With some of a group scrolled away, it's on one that's left
        #expect(number(on: [CGRect(x: 300, y: -90, width: 200, height: 60), CGRect(x: 300, y: 100, width: 150, height: 40)]) == CGPoint(x: 452, y: 98))
    }

    @Test func oneBoxGoesAroundEverything() throws {
        let button = CGRect(x: 100, y: 200, width: 90, height: 24)
        #expect(box(around: [button]) == button.insetBy(dx: -2, dy: -2))
        let group = [button, CGRect(x: 400, y: 300, width: 50, height: 40)]
        let around = try #require(box(around: group))
        #expect(group.allSatisfy { around.insetBy(dx: 4, dy: 4).contains($0) })
        // Its outline shows on every side, even around something as wide as the window
        for frame in [CGRect(x: 0, y: 100, width: 900, height: 40), CGRect(x: 0, y: 0, width: 900, height: 600), CGRect(x: 300, y: -500, width: 200, height: 3_000)] {
            #expect(window.insetBy(dx: 2, dy: 2).contains(try #require(box(around: [frame]))))
        }
        #expect(box(around: []) == nil)
        #expect(box(around: [CGRect(x: 100, y: -60, width: 90, height: 24)]) == nil)
        #expect(box(around: [CGRect(x: 899.5, y: 100, width: 90, height: 24)]) == nil)
    }

    @Test func aBadgeFadesOnlyWhenNothingIsLeft() {
        func badge(missing: [Bool]) -> AnnotationBadge {
            AnnotationBadge(
                id: UUID(), number: 1, position: .zero, text: "", elementName: "", status: .pending, statusLabel: "",
                elements: missing.enumerated().map { index, isMissing in
                    AnnotationBadge.Element(id: UUID(), frameAX: CGRect(x: CGFloat(index) * 100, y: 0, width: 50, height: 20), isMissing: isMissing, isStacked: false)
                },
                missingNotice: nil, openHint: ""
            )
        }
        #expect(!badge(missing: [false, true, true]).isMissing)
        #expect(badge(missing: [true, true]).isMissing)
        // Around the ones Loupe can find, or around where all of them were when it can't find any
        #expect(badge(missing: [false, false, true]).areaAX == CGRect(x: 0, y: 0, width: 150, height: 20))
        #expect(badge(missing: [true, true, true]).areaAX == CGRect(x: 0, y: 0, width: 250, height: 20))
    }

    /// Where a tooltip with about four lines of words at its widest would go
    private func tooltip(at badge: CGPoint, elements: [CGRect] = [], in overlay: CGSize) -> CGRect {
        TooltipLayout(badge: badge, elements: elements, overlay: overlay).frame(idealWidth: 700) { width in 60 + 16 * (700 / (width - 24)).rounded(.up) }
    }

    @Test func allOfATooltipShowsAndItsBadgeToo() {
        for overlay in [CGSize(width: 900, height: 600), CGSize(width: 230, height: 408), CGSize(width: 320, height: 240)] {
            for x in stride(from: 10, through: overlay.width - 8, by: 14) {
                for y in stride(from: 10, through: overlay.height - 8, by: 14) {
                    let badge = CGPoint(x: x, y: y)
                    let frame = tooltip(at: badge, in: overlay)
                    #expect(CGRect(origin: .zero, size: overlay).contains(frame), "\(badge) in \(overlay)")
                    #expect(!frame.contains(badge), "\(badge) in \(overlay)")
                }
            }
        }
    }

    @Test func anOpenMenuHidesTheOutlineBehindIt() {
        func outlines(menu: Bool, note: Bool, picksMore: Bool = true) -> Bool {
            OverlayWindowController.outlinesPicked(isMenuOpen: menu, isNoteOpen: note, canPickMore: picksMore)
        }
        // While picking, and while writing the note, but not while the app has a menu open
        #expect(outlines(menu: false, note: false))
        #expect(outlines(menu: false, note: true))
        #expect(!outlines(menu: true, note: true))
        // A note about something in a menu, which closed when the note opened
        #expect(!outlines(menu: false, note: true, picksMore: false))
    }

    @Test func aTooltipLeavesWhatItsAboutInView() {
        func tooltip(on elements: [CGRect], stacked: Bool = false) -> CGRect {
            self.tooltip(at: number(on: elements, stacked: stacked), elements: elements, in: overlay)
        }
        // One element: on the right when there's room, otherwise where it doesn't cover the element
        let title = CGRect(x: 180, y: 76, width: 180, height: 28)
        #expect(tooltip(on: [title]).minX > title.maxX)
        let button = CGRect(x: 790, y: 360, width: 86, height: 24)
        #expect(!tooltip(on: [button]).intersects(button))

        // Three buttons in a row, against the right edge
        let buttons = [CGRect(x: 640, y: 360, width: 60, height: 24), CGRect(x: 710, y: 360, width: 70, height: 24), CGRect(x: 790, y: 360, width: 90, height: 24)]
        let beside = tooltip(on: buttons)
        #expect(buttons.allSatisfy { !$0.intersects(beside) })
        // Rows as wide as the window: above the first
        let rows = (0..<3).map { CGRect(x: 0, y: 200 + CGFloat($0) * 40, width: 900, height: 40) }
        #expect(tooltip(on: rows, stacked: true).maxY <= 200)
        // No room above it, and never over the number being pointed at
        let atTop = rows.map { $0.offsetBy(dx: 0, dy: -140) }
        let mark = CGRect(origin: number(on: atTop, stacked: true), size: .zero).insetBy(dx: -10, dy: -10)
        #expect(!tooltip(on: atTop, stacked: true).intersects(mark))
    }

    @Test func theWindowOpensWhereThereIsRoom() {
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 900)
        func edge(_ area: CGRect) -> NSRectEdge { OverlayWindowController.edgeWithRoom(beside: area, in: screen) }
        #expect(edge(CGRect(x: 100, y: 300, width: 400, height: 200)) == .maxX)
        #expect(edge(CGRect(x: 800, y: 300, width: 600, height: 200)) == .minX)
        // As wide as the screen: below, or above when there's no room below
        #expect(edge(CGRect(x: 20, y: 500, width: 1400, height: 300)) == .maxY)
        #expect(edge(CGRect(x: 20, y: 50, width: 1400, height: 300)) == .minY)
        #expect(edge(screen) == .maxX)
    }

    @Test func theWindowNeverCoversTheNumber() {
        // A button, a line of text, a small icon and three buttons side by side. On screen, up is up.
        func onScreen(_ frame: CGRect) -> CGRect { CGRect(x: frame.minX, y: 600 - frame.maxY, width: frame.width, height: frame.height) }
        let button = CGRect(x: 300, y: 200, width: 90, height: 28)
        let text = CGRect(x: 300, y: 200, width: 140, height: 16)
        let icon = CGRect(x: 300, y: 200, width: 12, height: 12)
        for elements in [[button], [text], [icon], [button, button.offsetBy(dx: 100, dy: 0), text.offsetBy(dx: 200, dy: 4)]] {
            let area = onScreen(elements.reduce(CGRect.null) { $0.union($1) })
            let number = onScreen(OverlayWindowController.numberFrame(at: number(on: elements)))
            // Everything on the window's side of what it's put beside, since it can be any size
            let far: CGFloat = 5_000
            for (edge, window) in [
                (NSRectEdge.maxX, { (beside: CGRect) in CGRect(x: beside.maxX, y: -far, width: far, height: 2 * far) }),
                (.minX, { CGRect(x: $0.minX - far, y: -far, width: far, height: 2 * far) }),
                (.minY, { CGRect(x: -far, y: $0.maxY, width: 2 * far, height: far) }),
                (.maxY, { CGRect(x: -far, y: $0.minY - far, width: 2 * far, height: far) }),
            ] {
                let beside = OverlayWindowController.extended(area, past: number, on: edge)
                #expect(!window(beside).intersects(number))
                #expect(!window(beside).intersects(area))
                // Still centered on what the note is about
                let isAboveOrBelow = edge == .minY || edge == .maxY
                #expect(isAboveOrBelow ? beside.midX == area.midX : beside.midY == area.midY)
            }
        }
        // A list row has its number inside, up to the ring around it, so there the window stays close
        let row = CGRect(x: 100, y: 200, width: 500, height: 40)
        let inside = OverlayWindowController.numberFrame(at: number(on: [row], stacked: true))
        #expect(OverlayWindowController.extended(row, past: inside, on: .maxX).maxX <= row.maxX + 1)
    }

    @Test func theTooltipSaysHowManyAreMissing() {
        #expect(OverlayWindowController.missingNotice(missing: 0, of: 3) == nil)
        #expect(OverlayWindowController.missingNotice(missing: 1, of: 1) == "Can't find this element on screen right now")
        #expect(OverlayWindowController.missingNotice(missing: 2, of: 5) == "Can't find 2 of these 5 elements on screen right now")
        #expect(OverlayWindowController.missingNotice(missing: 5, of: 5) == "Can't find these elements on screen right now")
    }

    @Test func theLabelStaysOnScreenBesideThePointer() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = NSSize(width: 120, height: 30)
        for pointer in [NSPoint(x: 500, y: 400), NSPoint(x: 995, y: 400), NSPoint(x: 500, y: 5), NSPoint(x: 995, y: 5)] {
            let frame = CGRect(origin: ElementLabelWindowController.origin(beside: pointer, size: size, visibleFrame: screen), size: size)
            #expect(screen.contains(frame))
            #expect(!frame.contains(pointer))
        }
    }
}
