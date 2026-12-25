import Foundation
import AppKit

/// Generates markdown output from annotations for AI agents
public struct FeedbackOutputGenerator {

    public init() {}

    // MARK: - Disambiguation

    /// Generate a disambiguation hint using sibling context
    /// - Parameter element: The element to generate a hint for
    /// - Returns: A prose hint string, or nil if no useful context is available
    private func disambiguationHint(for element: NoteElement) -> String? {
        guard !element.siblings.isEmpty else { return nil }

        // Find the most descriptive nearby sibling (prefer one with a title)
        let bestSibling = element.siblings.first { $0.title != nil && !($0.title?.isEmpty ?? true) }
            ?? element.siblings.first { $0.identifier != nil && !($0.identifier?.isEmpty ?? true) }

        guard let sibling = bestSibling else { return nil }

        let siblingDesc: String
        let cleanRole = sibling.role.hasPrefix("AX") ? String(sibling.role.dropFirst(2)).lowercased() : sibling.role.lowercased()
        if let title = sibling.title, !title.isEmpty {
            siblingDesc = "\(cleanRole) \"\(title)\""
        } else if let identifier = sibling.identifier, !identifier.isEmpty {
            siblingDesc = "\(cleanRole) (\(identifier))"
        } else {
            return nil
        }

        // Build the search term from the element's identifier or title
        let searchTerm: String
        if let id = element.identifier, !id.isEmpty {
            searchTerm = id
        } else if let name = ElementKind.accessibleName(title: element.title, description: element.description) {
            searchTerm = name
        } else {
            return nil
        }

        return "This element is near \(siblingDesc): search for \"\(searchTerm)\" alongside \"\(sibling.title ?? sibling.identifier ?? "")\" in the same container"
    }

    // MARK: - Format Generation

    /// The whole document. Forensic output adds each element's frame and accessibility attributes.
    private func generate(
        annotations: [Annotation],
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?,
        isForensic: Bool
    ) -> String {
        var output = ""

        // Header with screen info
        output += "## App Feedback: \(appName)\n"
        if let bundleId = bundleIdentifier {
            output += "**Bundle ID:** \(bundleId)\n"
        }
        if let window = windowTitle {
            output += "**Window:** \(window)\n"
        }
        if let screen = NSScreen.main {
            let size = screen.frame.size
            output += "**Screen:** \(Int(size.width))×\(Int(size.height))\n"
        }
        output += "\n"

        if annotations.isEmpty {
            output += "_No annotations recorded._\n"
            return output
        }

        for annotation in annotations {
            // Always technical names, since this is read by agents
            output += "### \(annotation.badgeNumber). \(annotation.displayLabel(style: .technical))\n"
            let window = windowLine(for: annotation, isForensic: isForensic)

            if annotation.isGroup {
                output += "_This note is about all \(annotation.elements.count) elements below._\n"
                output += window
                for (index, element) in annotation.elements.enumerated() {
                    output += "\n#### Element \(index + 1): \(element.displayLabel(style: .technical))\n"
                    output += describe(element, isForensic: isForensic)
                }
                output += "\n"
            } else {
                output += describe(annotation.mainElement, window: window, isForensic: isForensic)
            }

            output += "**Feedback:** \(annotation.text)\n\n"
        }

        return output
    }

    private func windowLine(for annotation: Annotation, isForensic: Bool) -> String {
        guard let window = annotation.windowTitle else { return "" }
        if isForensic, let level = annotation.windowLevel {
            return "**Window:** \(window) (level: \(level))\n"
        }
        return "**Window:** \(window)\n"
    }

    /// Where an element is and how to find it in code
    /// - Parameter window: The line about its window. A group says it once for all its elements.
    private func describe(_ element: NoteElement, window: String = "", isForensic: Bool) -> String {
        var output = "**Location:** \(element.aiLocationString)\n"

        if let identifier = element.identifier, !identifier.isEmpty {
            output += "**Identifier:** \(identifier)\n"
        }

        // The words in a list row, which rarely has a name
        if let text = element.textInside, !text.isEmpty {
            output += "**Text:** \(text.joined(separator: ", "))\n"
        }

        // Siblings (if available)
        if let siblings = element.siblingContext, !siblings.isEmpty {
            output += "**Siblings:** \(siblings)\n"
        }

        output += window

        if isForensic {
            let frame = element.frame
            output += "**Frame:** x=\(Int(frame.origin.x)), y=\(Int(frame.origin.y)), w=\(Int(frame.width)), h=\(Int(frame.height))\n"

            if let allAttrs = element.allAttributes, !allAttrs.isEmpty {
                output += "**All Attributes:**\n"
                for (key, value) in allAttrs.sorted(by: { $0.key < $1.key }) {
                    output += "- \(key): \(value)\n"
                }
            }
        }

        let patterns = element.searchPatterns
        if !patterns.isEmpty {
            output += "**Search patterns:**\n"
            for pattern in patterns {
                output += "- `\(pattern)`\n"
            }
        }

        if let hint = disambiguationHint(for: element) {
            output += "**Disambiguation:** \(hint)\n"
        }
        return output
    }

    // MARK: - Public API

    /// Generate markdown feedback document from annotations
    /// - Parameters:
    ///   - annotations: The list of annotations to include
    ///   - appName: Name of the inspected application
    ///   - bundleIdentifier: Bundle ID of the inspected application
    ///   - windowTitle: Title of the inspected window
    ///   - settings: Output settings (format selection)
    /// - Returns: Formatted markdown string
    public func generateMarkdown(
        annotations: [Annotation],
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?,
        settings: LoupeSettings
    ) -> String {
        generate(
            annotations: annotations,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            isForensic: settings.outputFormat == .forensic
        )
    }

    /// Generate markdown with default detailed format
    public func generateMarkdown(
        annotations: [Annotation],
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?
    ) -> String {
        generate(
            annotations: annotations,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            isForensic: false
        )
    }

    /// Copy markdown to clipboard using specified settings
    public func copyToClipboard(
        annotations: [Annotation],
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?,
        settings: LoupeSettings
    ) {
        let markdown = generateMarkdown(
            annotations: annotations,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            settings: settings
        )

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    /// Copy markdown to clipboard with default detailed format
    public func copyToClipboard(
        annotations: [Annotation],
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?
    ) {
        let markdown = generateMarkdown(
            annotations: annotations,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle
        )

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }
}
