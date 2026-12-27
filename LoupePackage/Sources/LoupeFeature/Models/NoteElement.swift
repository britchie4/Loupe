import CoreGraphics
import Foundation

// MARK: - Note Element

/// One element a note is about, as it was when the note was made.
///
/// Most notes are about a single element, which the note keeps in its own fields
/// (`Annotation.elementRole` and so on). A note made on several elements at once keeps the
/// others as these. `Annotation.elements` gives every element the same way in both cases.
public struct NoteElement: Identifiable, Equatable, Codable, Sendable {
    /// A note's first element goes by the note's own id
    public let id: UUID
    public let role: String
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    /// The accessibility description, which names SwiftUI controls that have no title
    public let description: String?
    public let value: String?
    /// The words inside a list row or cell, which rarely has a name of its own
    public let textInside: [String]?
    /// In AX coordinates (top-left origin)
    public internal(set) var frame: CGRect
    /// Frame of the containing window, so the element's mark can follow the window
    public internal(set) var windowFrame: CGRect?
    public let hierarchyPath: [HierarchyNode]
    public let siblings: [SiblingInfo]
    public let allAttributes: [String: String]?

    public init(
        id: UUID = UUID(),
        role: String,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        textInside: [String]? = nil,
        frame: CGRect,
        windowFrame: CGRect? = nil,
        hierarchyPath: [HierarchyNode] = [],
        siblings: [SiblingInfo] = [],
        allAttributes: [String: String]? = nil
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.description = description
        self.value = value
        self.textInside = textInside
        self.frame = frame
        self.windowFrame = windowFrame
        self.hierarchyPath = hierarchyPath
        self.siblings = siblings
        self.allAttributes = allAttributes
    }

    /// - Parameter allAttributes: Every accessibility attribute, when read apart from the element
    public init(_ element: AXElementInfo, id: UUID = UUID(), allAttributes: [String: String]? = nil) {
        self.init(
            id: id,
            role: element.role,
            subrole: element.subrole,
            identifier: element.identifier,
            title: element.title,
            description: element.axDescription,
            value: element.value,
            textInside: element.textInside.isEmpty ? nil : element.textInside,
            frame: element.frame,
            windowFrame: element.windowFrame,
            hierarchyPath: element.hierarchyPath,
            siblings: element.siblings,
            allAttributes: allAttributes ?? element.allAttributes
        )
    }

    /// Rows, cells and menu items touch the next one, so marks on them stay inside. The same goes
    /// for a plain container that fills a cell, which is what a click in a SwiftUI table finds.
    var isStacked: Bool {
        let stacked: Set<String> = ["AXRow", "AXCell", "AXMenuItem"]
        guard role == "AXGroup" else { return stacked.contains(role) }
        // The path ends with the element itself
        return hierarchyPath.dropLast().last.map { stacked.contains($0.role) } ?? false
    }

    /// The words a person sees on the element, or nil when it has none
    public var visibleText: String? {
        ElementKind.visibleText(title: title, description: description, value: value, textInside: textInside, identifier: identifier)
    }

    /// Display label formatted according to the naming style
    public func displayLabel(style: NamingStyle) -> String {
        switch style {
        case .humanized:
            return ElementKind.label(role: role, title: title, description: description, value: value, textInside: textInside, identifier: identifier)
        case .technical:
            return ElementKind.technicalLabel(role: role, identifier: identifier, title: title, description: description)
        }
    }

    /// AI-friendly location string for identifying this element
    public var aiLocationString: String { hierarchyPath.aiLocationString }

    /// Search patterns that AI agents can use to find this element in code
    public var searchPatterns: [String] {
        SearchPatternGenerator.patterns(
            identifier: identifier, title: title, description: description, value: value, textInside: textInside, role: role
        )
    }

    /// Sibling context as a formatted string
    public var siblingContext: String? {
        guard !siblings.isEmpty else { return nil }
        return siblings.map(\.displayString).joined(separator: ", ")
    }
}

extension Collection where Element == NoteElement {
    /// What to call the elements together: the only one's name, or for several how many there
    /// are ("3 buttons")
    public func displayLabel(style: NamingStyle) -> String {
        guard count > 1 else { return first?.displayLabel(style: style) ?? "" }
        return ElementKind.groupLabel(roles: map(\.role), style: style)
    }
}

// MARK: - Reading Order

/// The order a person reads things on screen: top to bottom, then left to right
enum ReadingOrder {
    /// Things whose middles are within this height of each other count as one line
    static let sameLine: CGFloat = 9

    static func sorted<Item>(_ items: [Item], by frame: (Item) -> CGRect) -> [Item] {
        let topDown = items.sorted { frame($0).midY < frame($1).midY }
        var lines: [[Item]] = []
        var lineTop: CGFloat = 0
        for item in topDown {
            let middle = frame(item).midY
            if !lines.isEmpty, middle - lineTop < sameLine {
                lines[lines.count - 1].append(item)
            } else {
                lines.append([item])
                lineTop = middle
            }
        }
        return lines.flatMap { line in line.sorted { frame($0).minX < frame($1).minX } }
    }
}
