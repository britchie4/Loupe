import Foundation
import ApplicationServices
import AppKit

// MARK: - Relative Position

/// Describes the spatial relationship of a sibling element
public enum RelativePosition: String, Equatable, Codable, Sendable {
    case before  // Appears before in reading order (typically left/above)
    case after   // Appears after in reading order (typically right/below)
    case above   // Spatially above
    case below   // Spatially below
}

// MARK: - Sibling Info

/// Information about a sibling element for disambiguation context
public struct SiblingInfo: Equatable, Codable, Sendable {
    public let role: String
    public let identifier: String?
    public let title: String?
    public let relativePosition: RelativePosition

    public init(
        role: String,
        identifier: String?,
        title: String?,
        relativePosition: RelativePosition
    ) {
        self.role = role
        self.identifier = identifier
        self.title = title
        self.relativePosition = relativePosition
    }

    /// Human-readable description of the sibling
    public var displayString: String {
        let cleanRole = role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role.lowercased()
        let name: String
        if let title = title, !title.isEmpty {
            name = "\(cleanRole) \"\(title)\""
        } else if let identifier = identifier, !identifier.isEmpty {
            name = "\(cleanRole) (\(identifier))"
        } else {
            name = cleanRole
        }
        return "\(name) (\(relativePosition.rawValue))"
    }
}

// MARK: - Hierarchy Node

/// Represents a single node in the accessibility hierarchy with identifying attributes
public struct HierarchyNode: Equatable, Codable, Sendable {
    public let role: String
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    /// The accessibility description, which names SwiftUI controls that have no title
    public let description: String?

    public init(role: String, subrole: String? = nil, identifier: String? = nil, title: String? = nil, description: String? = nil) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.description = description
    }

    /// Annotated string with identifying attributes: AXGroup[identifier="toolbar"]
    public var annotatedString: String {
        ElementKind.technicalLabel(role: role, identifier: identifier, title: title, description: description)
    }

    /// Just the role name for compact display
    public var roleString: String { role }
}

// MARK: - HierarchyNode Array Extension

extension Array where Element == HierarchyNode {
    /// AI-friendly location string: AXWindow[title="App"] > AXGroup[identifier="toolbar"] > AXButton
    public var aiLocationString: String {
        map { $0.annotatedString }.joined(separator: " > ")
    }
}

// MARK: - Search Pattern Generator

/// Generates search patterns for AI agents to locate elements in code
public struct SearchPatternGenerator {
    /// Generate search patterns for an element
    /// - Parameters:
    ///   - identifier: The element's accessibility identifier
    ///   - title: The element's title
    ///   - description: The element's accessibility description, used when it has no title
    ///     (SwiftUI controls report their text there)
    ///   - value: The element's value. Used only for text labels, whose words live there
    ///   - textInside: The words inside a list row or cell, used when it has no name of its own
    ///   - role: The element's AX role
    /// - Returns: Array of regex patterns
    public static func patterns(
        identifier: String?, title: String?, description: String? = nil, value: String? = nil, textInside: [String]? = nil, role: String
    ) -> [String] {
        var patterns: [String] = []

        // Priority 1: Identifier-based patterns
        if let identifier = identifier, !identifier.isEmpty {
            let escapedIdentifier = sourceLiteralPattern(identifier)
            patterns.append("accessibilityIdentifier.*\(escapedIdentifier)")
            patterns.append(".accessibilityIdentifier\\(\"\(escapedIdentifier)\"\\)")

            // SF Symbol patterns: identifier contains dots and no spaces
            if looksLikeSFSymbol(identifier) {
                patterns.append("Image\\(systemName: \"\(escapedIdentifier)\"\\)")
                patterns.append("systemSymbolName.*\(escapedIdentifier)")
                patterns.append("Label.*\(escapedIdentifier)")
            }
        }

        // Priority 2: Name-based patterns (the title, or the description when there is no title)
        let hasTitle = !(title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let name = ElementKind.accessibleName(title: title, description: description) {
            let escapedName = sourceLiteralPattern(name)
            patterns.append("Text\\(\"\(escapedName)\"\\)")
            patterns.append("Button\\(\"\(escapedName)\"\\)")
            if !hasTitle {
                // A description can also come from an explicit accessibility label in code
                patterns.append("accessibilityLabel\\(\"\(escapedName)\"\\)")
            }
            patterns.append("\(role).*\(escapedName)")
        } else if let text = labelText(value: value, role: role) {
            // A text label has no name of its own: its words are its value
            let escapedText = sourceLiteralPattern(text)
            patterns.append("Text\\(\"\(escapedText)\"\\)")
            patterns.append("\"\(escapedText)\"")
        } else {
            // A list row is found by what it shows. Its first words are usually its heading.
            for text in (textInside ?? []).prefix(2) {
                guard let words = searchableText(text) else { continue }
                patterns.append("\"\(sourceLiteralPattern(words))\"")
            }
        }

        return patterns
    }

    /// A pattern that matches some on-screen text as it's written inside a Swift string literal.
    /// The text is escaped twice: first as source writes it (a quote or backslash gets a backslash),
    /// then for regular expressions, so a name like `What's new?` or `Price (USD)` matches itself
    /// instead of being read as regex syntax. Only the characters every common regex engine treats
    /// as special are escaped, so the pattern works in grep -E, ripgrep and Swift alike.
    static func sourceLiteralPattern(_ text: String) -> String {
        let source = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let special: Set<Character> = ["\\", ".", "^", "$", "|", "?", "*", "+", "(", ")", "[", "]", "{", "}"]
        var pattern = ""
        for character in source {
            if special.contains(character) { pattern.append("\\") }
            pattern.append(character)
        }
        return pattern
    }

    /// The words of a text label, when they are short enough to search code for.
    /// Longer or multi-line text is usually content, not a string in the source.
    private static func labelText(value: String?, role: String) -> String? {
        role == "AXStaticText" ? searchableText(value) : nil
    }

    private static func searchableText(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 80, !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    /// Heuristic: if the string contains dots and no spaces, it's likely an SF Symbol name
    private static func looksLikeSFSymbol(_ name: String) -> Bool {
        name.contains(".") && !name.contains(" ")
    }
}

// MARK: - AX Element Info

/// Represents metadata extracted from an AXUIElement. It's read off the main thread and never
/// changes afterwards; the element reference inside it may be used from any thread.
public struct AXElementInfo: Identifiable, Equatable, @unchecked Sendable {
    public let id = UUID()
    public let role: String
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    public let value: String?
    public let frame: CGRect
    public let hierarchyPath: [HierarchyNode]

    /// The raw AXUIElement reference (for further queries if needed)
    public let element: AXUIElement

    // MARK: - Extended Properties (for detailed/forensic output)

    /// Sibling elements for disambiguation context
    public let siblings: [SiblingInfo]

    /// AXDescription attribute
    public let axDescription: String?

    /// The words inside a list row or cell that has no name of its own, in reading order
    public let textInside: [String]

    /// AXHelp attribute
    public let help: String?

    /// AXRoleDescription attribute
    public let roleDescription: String?

    /// Whether the element is enabled
    public let enabled: Bool?

    /// Whether the element is focused
    public let focused: Bool?

    // MARK: - Window Context

    /// Frame of the containing window
    public let windowFrame: CGRect?

    /// Title of the containing window
    public let windowTitle: String?

    /// Window level (z-order)
    public let windowLevel: Int?

    // MARK: - Forensic Data

    /// All accessibility attributes (for forensic output mode)
    public let allAttributes: [String: String]?

    // MARK: - Initialization

    public init(
        role: String,
        subrole: String? = nil,
        identifier: String?,
        title: String?,
        value: String?,
        frame: CGRect,
        hierarchyPath: [HierarchyNode],
        element: AXUIElement,
        siblings: [SiblingInfo] = [],
        axDescription: String? = nil,
        textInside: [String] = [],
        help: String? = nil,
        roleDescription: String? = nil,
        enabled: Bool? = nil,
        focused: Bool? = nil,
        windowFrame: CGRect? = nil,
        windowTitle: String? = nil,
        windowLevel: Int? = nil,
        allAttributes: [String: String]? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.value = value
        self.frame = frame
        self.hierarchyPath = hierarchyPath
        self.element = element
        self.siblings = siblings
        self.axDescription = axDescription
        self.textInside = textInside
        self.help = help
        self.roleDescription = roleDescription
        self.enabled = enabled
        self.focused = focused
        self.windowFrame = windowFrame
        self.windowTitle = windowTitle
        self.windowLevel = windowLevel
        self.allAttributes = allAttributes
    }

    // MARK: - Computed Properties

    /// Formatted hierarchy path for display (role names only)
    public var formattedPath: String {
        hierarchyPath.map { $0.roleString }.joined(separator: " → ")
    }

    /// AI-friendly location string for identifying this element in code
    /// Format: AXWindow[title="App"] > AXGroup[identifier="toolbar"] > AXButton[identifier="submit", title="Submit"]
    public var aiLocationString: String {
        hierarchyPath.aiLocationString
    }

    /// Display label formatted according to the naming style
    /// - Parameter style: The naming style to use
    /// - Returns: Formatted element name
    public func displayLabel(style: NamingStyle) -> String {
        switch style {
        case .humanized:
            return ElementKind.label(role: role, title: title, description: axDescription, value: value, textInside: textInside, identifier: identifier)
        case .technical:
            return ElementKind.technicalLabel(role: role, identifier: identifier, title: title, description: axDescription)
        }
    }

    /// Short display label for the element (defaults to humanized)
    public var displayLabel: String {
        displayLabel(style: .humanized)
    }

    /// Sibling context as a string for output
    public var siblingContextString: String? {
        guard !siblings.isEmpty else { return nil }
        return siblings.map { $0.displayString }.joined(separator: ", ")
    }

    /// Search patterns that AI agents can use to find this element in code
    public var searchPatterns: [String] {
        SearchPatternGenerator.patterns(
            identifier: identifier, title: title, description: axDescription, value: value, textInside: textInside, role: role
        )
    }

    public static func == (lhs: AXElementInfo, rhs: AXElementInfo) -> Bool {
        // Compare by frame and role since AXUIElement isn't Equatable
        lhs.frame == rhs.frame && lhs.role == rhs.role && lhs.identifier == rhs.identifier
    }
}

// MARK: - Target App

/// Represents a running application that can be inspected
public struct TargetApp: Identifiable, Hashable {
    public let id: pid_t
    public let name: String
    public let bundleIdentifier: String?
    public let icon: NSImage?
    /// The app lives only in the menu bar (no Dock icon). Everything it shows is a menu,
    /// dropdown or panel that opens from its menu bar icon.
    public let isMenuBarOnly: Bool

    init(id: pid_t, name: String, bundleIdentifier: String? = nil, icon: NSImage? = nil, isMenuBarOnly: Bool = false) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.icon = icon
        self.isMenuBarOnly = isMenuBarOnly
    }

    public init(from app: NSRunningApplication) {
        self.id = app.processIdentifier
        self.name = app.localizedName ?? "Unknown"
        self.bundleIdentifier = app.bundleIdentifier
        self.icon = app.icon
        self.isMenuBarOnly = app.activationPolicy == .accessory
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// What its notes are kept under, which is the same each time the app runs
    var notesKey: String { AnnotationStore.appKey(bundleIdentifier: bundleIdentifier, appName: name) }

    /// Whether the app has quit, or is on its way out. macOS brings the next app forward as soon
    /// as this one starts to go, and says that it quit a little later.
    var hasQuit: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, id]
        guard sysctl(&query, u_int(query.count), &info, &size, nil, 0) == 0 else { return false }
        let process = info.kp_proc
        return size == 0 || process.p_flag & P_WEXIT != 0 || Int32(process.p_stat) == SZOMB
    }

    /// Whether macOS still has the app in its list of running apps
    var isListed: Bool { NSRunningApplication(processIdentifier: id) != nil }

    /// Whether the app lives only in the menu bar right now. Apps can switch while they run,
    /// for example showing a Dock icon while their Settings window is open.
    public var isMenuBarOnlyNow: Bool {
        NSRunningApplication(processIdentifier: id).map { $0.activationPolicy == .accessory } ?? isMenuBarOnly
    }

    public static func == (lhs: TargetApp, rhs: TargetApp) -> Bool {
        lhs.id == rhs.id
    }
}
