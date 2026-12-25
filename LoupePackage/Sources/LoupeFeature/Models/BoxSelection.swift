@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - What a box can catch

/// How the kinds of element a window is made of behave when a box is dragged over them
enum BoxRules {
    /// Things a person sees as one piece: controls, text and pictures. A box catches them whole,
    /// so Loupe doesn't look for parts inside them.
    static let onePiece: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXIncrementor",
        "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField", "AXComboBox", "AXColorWell",
        "AXDateField", "AXTimeField", "AXDateTimeArea", "AXLink", "AXDisclosureTriangle", "AXLevelIndicator",
        "AXProgressIndicator", "AXBusyIndicator", "AXRelevanceIndicator", "AXStaticText", "AXImage", "AXHeading",
    ]

    /// Parts of the window's machinery rather than its content. A box passes over them, and
    /// over anything inside them.
    static let passedOver: Set<String> = [
        "AXScrollBar", "AXSplitter", "AXValueIndicator", "AXColumn", "AXRuler", "AXRulerMarker", "AXGrowArea",
        "AXMatte", "AXMenu", "AXMenuBar", "AXMenuBarItem", "AXMenuItem", "AXListMarker",
    ]

    /// Windows, and the things that open on top of them. A box stays inside the one it started in.
    static let windows: Set<String> = ["AXWindow", "AXSheet", "AXPopover", "AXDrawer"]

    /// How much of an element a box has to cover to catch it. Anything it touches counts, but
    /// not an edge it only brushes past.
    static let touch: CGFloat = 3

    static func touches(_ box: CGRect, _ frame: CGRect) -> Bool {
        let overlap = box.intersection(frame)
        guard !overlap.isNull else { return false }
        return overlap.width >= min(touch, frame.width / 2) && overlap.height >= min(touch, frame.height / 2)
    }

    /// Whether a box reaches an element from side to side, however far above or below it is
    static func reaches(_ box: CGRect, across frame: CGRect) -> Bool {
        min(box.maxX, frame.maxX) - max(box.minX, frame.minX) >= min(touch, frame.width / 2)
    }

    /// The box between two points. Dragging straight along a line of buttons makes a box with
    /// almost no height, which still touches them.
    static func box(from start: CGPoint, to end: CGPoint) -> CGRect {
        let box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        return box.insetBy(dx: min(0, (box.width - touch) / 2), dy: min(0, (box.height - touch) / 2))
    }
}

// MARK: - Window contents

/// What a window has on screen that a box can catch, as far as Loupe has read it
struct WindowContents: Sendable {
    /// Something a person sees in the window: a control, some text, a picture or a list row
    struct Item: Identifiable, Sendable {
        let id: Int
        let element: UncheckedElement
        let role: String
        var subrole: String?
        var identifier: String?
        var title: String?
        var description: String?
        var value: String?
        /// The words inside a list row
        var textInside: [String] = []
        /// In AX coordinates (top-left origin)
        let frame: CGRect
        /// The part that's showing, leaving out what's scrolled away
        let visibleFrame: CGRect
        /// The list row it's in, as an index into `rows`
        var row: Int?
    }

    struct Row: Sendable {
        var item: Item
        /// The items in it, by id
        var parts: [Int] = []
        /// Elements in it that Loupe hasn't read yet
        var unread = 0
    }

    private(set) var items: [Item] = []
    private(set) var rows: [Row] = []

    // MARK: Filling in

    /// - Parameters:
    ///   - unread: How many elements it holds that are still to be read
    ///   - makeItem: Given the id to use. Rows count down from -1, apart from other items.
    /// - Returns: The row's index
    mutating func addRow(unread: Int, _ makeItem: (Int) -> Item) -> Int {
        rows.append(Row(item: makeItem(-1 - rows.count), unread: unread))
        return rows.count - 1
    }

    /// - Parameter makeItem: Given the id to use
    mutating func add(_ makeItem: (Int) -> Item) {
        let item = makeItem(items.count)
        items.append(item)
        if let row = item.row { rows[row].parts.append(item.id) }
    }

    /// One of a row's elements was read, and turned out to hold this many more
    mutating func didRead(inRow row: Int, found more: Int) {
        rows[row].unread += more - 1
        guard rows[row].unread == 0 else { return }
        rows[row].item.textInside = RowText.words(in: rows[row].parts.map { items[$0] }.map {
            RowText.Piece(role: $0.role, title: $0.title, description: $0.description, value: $0.value, frame: $0.frame)
        })
    }

    // MARK: Catching

    /// What a box catches, in reading order. The highlight while dragging and the note that
    /// opens afterwards both come from here, so they always agree.
    ///
    /// - Anything the box touches is caught.
    /// - Something behind the box that also has things on top of it (a background picture, a page
    ///   of text) isn't: the box is picking among what's in front.
    /// - Catching everything in a list row catches the row itself.
    /// - A box drawn across several rows, from one side to the other, is picking rows. The first
    ///   and last count even when it covers only part of their height.
    func caught(by box: CGRect) -> [Item] {
        let touched = items.filter { BoxRules.touches(box, $0.visibleFrame) }
        let behind = touched.filter { $0.visibleFrame.contains(box) }
        var caught = behind.count == touched.count
            ? behind.min { $0.visibleFrame.width * $0.visibleFrame.height < $1.visibleFrame.width * $1.visibleFrame.height }.map { [$0] } ?? []
            : touched.filter { !$0.visibleFrame.contains(box) }

        let caughtIDs = Set(caught.map(\.id))
        // The arrow that opens a row in an outline is easy to miss, and not what makes it whole
        func needed(in row: Row) -> [Item] { row.parts.map { items[$0] }.filter { $0.role != "AXDisclosureTriangle" } }
        let crossed = rows.filter { row in
            guard row.unread == 0 else { return false }
            guard !row.parts.isEmpty else { return BoxRules.touches(box, row.item.visibleFrame) }
            let needed = needed(in: row)
            return needed.contains { caughtIDs.contains($0.id) } && needed.allSatisfy { BoxRules.reaches(box, across: $0.visibleFrame) }
        }
        for row in crossed where crossed.count > 1 || needed(in: row).allSatisfy({ caughtIDs.contains($0.id) }) {
            let parts = Set(row.parts)
            caught.removeAll { parts.contains($0.id) }
            caught.append(row.item)
        }
        return ReadingOrder.sorted(caught, by: \.visibleFrame)
    }
}

extension UncheckedElement {
    /// Whether both refer to the same element in the app
    func isSame(as other: UncheckedElement) -> Bool { CFEqual(element, other.element) }
}

// MARK: - The words in a row

/// What a person would call a list row: the text inside it
enum RowText {
    struct Piece {
        var role: String
        var title: String?
        var description: String?
        var value: String?
        var frame: CGRect
    }

    /// Enough to recognise a row by, without keeping everything in it
    static let limit = 4

    /// The words inside a row, in reading order. A picture's description only counts when
    /// there's no text at all.
    static func words(in pieces: [Piece]) -> [String] {
        let ordered = ReadingOrder.sorted(pieces, by: \.frame)
        let text = ordered.filter { $0.role != "AXImage" }.compactMap(words)
        return Array((text.isEmpty ? ordered.compactMap(words) : text).prefix(limit))
    }

    private static func words(of piece: Piece) -> String? {
        let named = ElementKind.accessibleName(title: piece.title, description: piece.description)
        // Text keeps its words in its value. A checkbox's value is only whether it's on.
        let isText = ["AXStaticText", "AXTextField"].contains(piece.role)
        let value = piece.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return isText && !value.isEmpty ? value : named
    }
}
