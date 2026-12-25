import Foundation

/// What Loupe uses to recognise a note's element again after the app changes, for example
/// after a coding agent moves a button: its role, a developer-given identifier, its name
/// and, for text labels, its words. Position is only used to choose between look-alikes.
public struct ElementFingerprint: Equatable, Sendable {
    public let role: String
    public let subrole: String?
    /// A developer-assigned identifier. Generated ones ("_NS:31") can change between
    /// launches, so they're left out.
    public let identifier: String?
    /// The element's title, or its accessibility description when it has no title
    public let name: String?
    /// The words of a text label, which keeps them in its value rather than a title
    public let text: String?
    /// Roles from the app down to the element itself
    public let pathRoles: [String]

    /// A score of at least this means the identifier, name or words match,
    /// not just the role and place in the window
    public static let confidentScore = 40

    public init(
        role: String,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        pathRoles: [String] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = Self.stableIdentifier(identifier)
        self.name = ElementKind.accessibleName(title: title, description: description)
        if role == "AXStaticText", let words = value?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty {
            self.text = words
        } else {
            self.text = nil
        }
        self.pathRoles = pathRoles
    }

    public init(element: NoteElement) {
        self.init(
            role: element.role,
            subrole: element.subrole,
            identifier: element.identifier,
            title: element.title,
            description: element.description,
            value: element.value,
            pathRoles: element.hierarchyPath.map(\.role)
        )
    }

    /// The note's element, or the first of a group
    public init(annotation: Annotation) {
        self.init(element: annotation.mainElement)
    }

    /// Whether there's anything to recognise the element by besides its role and place.
    /// Without it, Loupe can only check that an element of the same kind is still at the badge.
    public var hasIdentity: Bool {
        identifier != nil || name != nil || text != nil
    }

    /// How well another element matches this one, or nil when it can't be the same element
    /// (a different role, or a different developer-given identifier).
    public func matchScore(_ candidate: ElementFingerprint) -> Int? {
        guard candidate.role == role else { return nil }
        var score = 0
        if let identifier {
            if candidate.identifier == identifier {
                score += 100
            } else if candidate.identifier != nil {
                return nil
            }
        }
        if let name, candidate.name == name { score += 50 }
        if let text, candidate.text == text { score += 40 }
        if let subrole, candidate.subrole == subrole { score += 2 }
        if Self.pathsMatch(pathRoles, candidate.pathRoles) { score += 10 }
        return score
    }

    /// Whether two role paths are the same. Paths recorded for very deep elements stop
    /// short of the app, so a shorter path matches the end of a longer one.
    static func pathsMatch(_ a: [String], _ b: [String]) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let shorter = a.count <= b.count ? a : b
        let longer = a.count <= b.count ? b : a
        return longer.suffix(shorter.count).elementsEqual(shorter)
    }

    /// The identifier, unless it's empty or one the system generated
    static func stableIdentifier(_ identifier: String?) -> String? {
        guard let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, !trimmed.hasPrefix("_"), UUID(uuidString: trimmed) == nil,
              !isActionName(trimmed) else {
            return nil
        }
        return trimmed
    }

    /// Whether an "identifier" is really the name of the action a menu item runs, such as
    /// `menuAction:` (which SwiftUI gives every menu item) or `terminate:`. macOS reports these
    /// where a developer's accessibility identifier would go, but no code sets them as one, so
    /// they'd send an agent searching for an identifier that doesn't exist.
    static func isActionName(_ identifier: String) -> Bool {
        identifier.range(of: #"^[A-Za-z_][A-Za-z0-9_]*:([A-Za-z_][A-Za-z0-9_]*:)*$"#, options: .regularExpression) != nil
    }

    /// The identifier as Loupe records it: action names left out
    static func developerIdentifier(_ identifier: String?) -> String? {
        guard let identifier, !isActionName(identifier.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return identifier
    }
}
