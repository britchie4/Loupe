import AppKit
@preconcurrency import ApplicationServices

/// Lets an accessibility element cross to a background read. The reference never
/// changes, and the Accessibility API may be called from any thread.
struct UncheckedElement: @unchecked Sendable {
    let element: AXUIElement
}

/// Runs reads of other apps away from the main thread. Each one waits for the other app to
/// answer, so on the main thread a busy app, or one paused in the debugger, would freeze Loupe.
enum AXWork {
    /// Quick reads that follow the pointer and the window. Several can wait at once, so one
    /// stuck on an app that isn't answering doesn't hold up the next.
    static let live = DispatchQueue(label: "loupe.accessibility.live", qos: .userInteractive, attributes: .concurrent)
    /// Agents' searches, one at a time so they don't bog down the inspected app
    static let search = DispatchQueue(label: "loupe.accessibility.search", qos: .utility)

    static func run<Value: Sendable>(on queue: DispatchQueue = live, _ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

// MARK: - Reader

/// One pass of reading another app's interface. Reads only; it never presses or changes anything.
///
/// macOS gives up on a single read after about 1.5 seconds, but describing one element takes
/// dozens of reads. So the pass stops at the first read that goes unanswered, or when its time
/// is up, and every read after that returns nothing right away. `stop` says which happened.
///
/// Make a new reader for each pass, and use it from one thread at a time.
final class AXReader {
    enum Stop: Equatable, Sendable {
        /// The app didn't answer: it's busy, hung or paused in the debugger
        case notResponding
        case outOfTime
    }

    /// Why the pass ended early, or nil while it's still going
    private(set) var stop: Stop?
    private let deadline: ContinuousClock.Instant?

    /// macOS reports the same error for a read it refused at once, which some apps do for a few
    /// attributes. Only one that kept Loupe waiting this long means the app isn't answering.
    static let unansweredAfter: Duration = .milliseconds(200)
    /// Longest text kept from one attribute, since a text area's value is its whole document
    static let attributeTextLimit = 500

    /// - Parameter timeLimit: How long the whole pass may take, or nil for no limit
    init(timeLimit: Duration? = nil) {
        deadline = timeLimit.map { ContinuousClock.now + $0 }
    }

    /// Make one request of the app, unless the pass has already ended
    private func ask(_ request: () -> AXError) -> Bool {
        guard stop == nil else { return false }
        let start = ContinuousClock.now
        if let deadline, start >= deadline {
            stop = .outOfTime
            return false
        }
        let result = request()
        if Self.isUnanswered(result, after: ContinuousClock.now - start) { stop = .notResponding }
        return result == .success
    }

    static func isUnanswered(_ result: AXError, after wait: Duration) -> Bool {
        result == .cannotComplete && wait >= unansweredAfter
    }

    // MARK: Single attributes

    func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard ask({ AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }) else { return nil }
        return value
    }

    /// Several attributes in one request, in the order asked for. One the element doesn't have
    /// comes back as an error value, which fails any cast to the type it should have been.
    /// - Returns: An empty array when the element is gone
    func values(_ element: AXUIElement, _ attributes: [String]) -> [AnyObject] {
        var values: CFArray?
        guard ask({ AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) }) else { return [] }
        return values as? [AnyObject] ?? []
    }

    func string(_ element: AXUIElement, _ attribute: String) -> String? {
        value(element, attribute) as? String
    }

    func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        value(element, attribute) as? Bool
    }

    func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func children(of element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    /// What's inside an element, leaving out what a long list has scrolled away when the list
    /// says which rows are showing. Saves asking about thousands of rows nobody can see.
    func shownChildren(of element: AXUIElement, role: String) -> [AXUIElement] {
        guard role == kAXTableRole || role == kAXOutlineRole,
              let rows = value(element, kAXVisibleRowsAttribute) as? [AXUIElement], !rows.isEmpty else {
            return children(of: element)
        }
        return [self.element(element, kAXHeaderAttribute)].compactMap { $0 } + rows
    }

    func windows(of app: AXUIElement) -> [AXUIElement] {
        value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        element(app, kAXFocusedWindowAttribute)
    }

    /// The window the app is working in: the focused one, else its first
    func mainWindow(of app: AXUIElement) -> AXUIElement? {
        focusedWindow(of: app) ?? windows(of: app).first
    }

    /// The app's element at a screen point (AX coordinates, top-left origin)
    func element(at point: CGPoint, in app: AXUIElement) -> AXUIElement? {
        var element: AXUIElement?
        guard ask({ AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) }) else { return nil }
        return element
    }

    /// The element itself or the nearest one around it of a kind, a few steps up at most
    func ancestor(of element: AXUIElement, role: String) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0...ElementSearch.ancestorsToCheck {
            guard let node = current else { return nil }
            if string(node, kAXRoleAttribute) == role { return node }
            current = self.element(node, kAXParentAttribute)
        }
        return nil
    }

    func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute),
              let dimensions = value(element, kAXSizeAttribute) else { return nil }
        return Self.frame(position: position, size: dimensions)
    }

    /// A frame from an element's position and size, when they were read along with other attributes
    static func frame(position: CFTypeRef, size dimensions: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(dimensions) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// The part of some text's frame that its words take up, from side to side
    /// - Returns: nil when the app doesn't say. How far down the words start isn't reliable (a
    ///   title drawn in the middle of its frame is reported at the top), so that's left as it is.
    func frameOfWords(_ text: String, in element: AXUIElement, frame: CGRect) -> CGRect? {
        var range = CFRange(location: 0, length: text.utf16.count)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard ask({
            AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &value)
        }), let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var words = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &words), words.width > 0 else { return nil }
        let part = frame.intersection(CGRect(x: words.minX, y: frame.minY, width: words.width, height: frame.height))
        return part.isNull ? nil : part
    }

    /// The element's accessibility identifier, leaving out action names such as `menuAction:`
    /// that macOS reports for menu items in its place
    func developerIdentifier(of element: AXUIElement) -> String? {
        ElementFingerprint.developerIdentifier(string(element, kAXIdentifierAttribute))
    }

    func fingerprint(of element: AXUIElement, role: String, pathRoles: [String]) -> ElementFingerprint {
        ElementFingerprint(
            role: role,
            subrole: string(element, kAXSubroleAttribute),
            identifier: string(element, kAXIdentifierAttribute),
            title: string(element, kAXTitleAttribute),
            description: string(element, kAXDescriptionAttribute),
            value: role == "AXStaticText" ? string(element, kAXValueAttribute) : nil,
            pathRoles: pathRoles
        )
    }

    // MARK: Describing an element

    /// Everything Loupe shows about an element, or nil if it's gone or the app stopped answering
    func info(for element: AXUIElement) -> AXElementInfo? {
        guard let role = string(element, kAXRoleAttribute) else { return nil }
        let frame = frame(element) ?? .zero
        let window = enclosingWindow(of: element)
        let title = string(element, kAXTitleAttribute)
        let description = string(element, kAXDescriptionAttribute)
        let info = AXElementInfo(
            role: role,
            subrole: string(element, kAXSubroleAttribute),
            identifier: developerIdentifier(of: element),
            title: title,
            value: string(element, kAXValueAttribute),
            frame: frame,
            hierarchyPath: hierarchyPath(from: element),
            element: element,
            siblings: siblings(of: element, elementFrame: frame, maxCount: 4),
            axDescription: description,
            textInside: ElementKind.accessibleName(title: title, description: description) == nil
                ? textInside(element, role: role) : [],
            help: string(element, kAXHelpAttribute),
            roleDescription: string(element, kAXRoleDescriptionAttribute),
            enabled: bool(element, kAXEnabledAttribute),
            focused: bool(element, kAXFocusedAttribute),
            windowFrame: window.flatMap(self.frame),
            windowTitle: window.flatMap { string($0, kAXTitleAttribute) }
        )
        // Half an answer would put the highlight, or a note, in the wrong place
        return stop == nil ? info : nil
    }

    /// The words inside a list row or cell, which is what a person knows it by
    private func textInside(_ element: AXUIElement, role: String) -> [String] {
        guard role == kAXRowRole || role == kAXCellRole else { return [] }
        let attributes = [
            kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
        ]
        var pieces: [RowText.Piece] = []
        var queue = children(of: element)
        var index = 0
        while index < queue.count, index < 40, stop == nil {
            let child = queue[index]
            index += 1
            let values = values(child, attributes)
            guard values.count == attributes.count, let role = values[0] as? String else { continue }
            guard BoxRules.onePiece.contains(role) else {
                queue += children(of: child)
                continue
            }
            pieces.append(RowText.Piece(
                role: role,
                title: values[1] as? String,
                description: values[2] as? String,
                value: values[3] as? String,
                frame: Self.frame(position: values[4], size: values[5]) ?? .zero
            ))
        }
        return RowText.words(in: pieces)
    }

    private func hierarchyPath(from element: AXUIElement) -> [HierarchyNode] {
        var path: [HierarchyNode] = []
        var current: AXUIElement? = element
        // The limit guards against an app whose elements lead back to themselves
        while let node = current, path.count <= 20 {
            if let role = string(node, kAXRoleAttribute) {
                path.insert(HierarchyNode(
                    role: role,
                    subrole: string(node, kAXSubroleAttribute),
                    identifier: developerIdentifier(of: node),
                    title: string(node, kAXTitleAttribute),
                    description: string(node, kAXDescriptionAttribute)
                ), at: 0)
            }
            current = self.element(node, kAXParentAttribute)
        }
        return path
    }

    private func enclosingWindow(of element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        var steps = 0
        while let node = current, steps <= 60 {
            if string(node, kAXRoleAttribute) == kAXWindowRole { return node }
            current = self.element(node, kAXParentAttribute)
            steps += 1
        }
        return nil
    }

    /// The elements either side of this one, which help tell it apart from others like it
    private func siblings(of element: AXUIElement, elementFrame: CGRect, maxCount: Int) -> [SiblingInfo] {
        guard let parent = self.element(element, kAXParentAttribute) else { return [] }
        let children = children(of: parent)
        // Compare the elements themselves first, which asks the app nothing: comparing frames
        // meant hundreds of reads in a long list, and could pick another row at the same spot
        guard let index = children.firstIndex(where: { CFEqual($0, element) })
                ?? children.firstIndex(where: { frame($0) == elementFrame }) else { return [] }

        let before = children[max(0, index - maxCount / 2)..<index]
            .compactMap { siblingInfo($0, relativeTo: elementFrame, isBefore: true) }
        let after = children[(index + 1)...].prefix(maxCount - before.count)
            .compactMap { siblingInfo($0, relativeTo: elementFrame, isBefore: false) }
        return before + after
    }

    private func siblingInfo(_ element: AXUIElement, relativeTo reference: CGRect, isBefore: Bool) -> SiblingInfo? {
        guard let role = string(element, kAXRoleAttribute) else { return nil }
        let frame = frame(element) ?? .zero
        let position: RelativePosition
        if isBefore {
            position = frame.maxY < reference.minY - 10 ? .above : .before
        } else {
            position = frame.minY > reference.maxY + 10 ? .below : .after
        }
        return SiblingInfo(
            role: role,
            identifier: developerIdentifier(of: element),
            // SwiftUI controls have no title; their text is the accessibility description
            title: ElementKind.accessibleName(
                title: string(element, kAXTitleAttribute),
                description: string(element, kAXDescriptionAttribute)
            ),
            relativePosition: position
        )
    }

    // MARK: Every attribute

    /// Every accessibility attribute the element has, as text (for Forensic output and get_note)
    func allAttributes(of element: AXUIElement) -> [String: String] {
        var names: CFArray?
        guard ask({ AXUIElementCopyAttributeNames(element, &names) }), let names = names as? [String] else { return [:] }
        var attributes: [String: String] = [:]
        for name in names {
            if let value = value(element, name) { attributes[name] = text(for: value) }
        }
        return attributes
    }

    /// An attribute's value as one line of text
    private func text(for value: CFTypeRef) -> String {
        if CFGetTypeID(value) == AXUIElementGetTypeID() {
            // Another element, such as the window it's in: say which one
            let element = value as! AXUIElement
            guard let role = string(element, kAXRoleAttribute) else { return "another element" }
            return ElementKind.technicalLabel(
                role: role,
                identifier: developerIdentifier(of: element),
                title: string(element, kAXTitleAttribute),
                description: string(element, kAXDescriptionAttribute)
            )
        }
        return Self.text(for: value)
    }

    static func text(for value: CFTypeRef) -> String {
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((value as! CFBoolean)) ? "true" : "false"
        }
        if CFGetTypeID(value) == AXValueGetTypeID() {
            return text(for: value as! AXValue)
        }
        switch value {
        case let string as String: return shortened(string)
        case let string as NSAttributedString: return shortened(string.string)
        case let number as NSNumber: return number.stringValue
        case let url as URL: return shortened(url.absoluteString)
        case let list as [Any]: return list.count == 1 ? "1 item" : "\(list.count) items"
        default: return "<\(CFCopyTypeIDDescription(CFGetTypeID(value)) as String? ?? "unknown")>"
        }
    }

    private static func text(for value: AXValue) -> String {
        var point = CGPoint.zero
        var size = CGSize.zero
        var rect = CGRect.zero
        var range = CFRange(location: 0, length: 0)
        switch AXValueGetType(value) {
        case .cgPoint where AXValueGetValue(value, .cgPoint, &point):
            return "x=\(whole(point.x)), y=\(whole(point.y))"
        case .cgSize where AXValueGetValue(value, .cgSize, &size):
            return "w=\(whole(size.width)), h=\(whole(size.height))"
        case .cgRect where AXValueGetValue(value, .cgRect, &rect):
            return "x=\(whole(rect.minX)), y=\(whole(rect.minY)), w=\(whole(rect.width)), h=\(whole(rect.height))"
        case .cfRange where AXValueGetValue(value, .cfRange, &range):
            return "location=\(range.location), length=\(range.length)"
        default:
            return "<AXValue>"
        }
    }

    /// A coordinate without decimals. Apps can report infinite ones, which `Int` can't hold.
    private static func whole(_ number: CGFloat) -> String {
        String(format: "%.0f", number)
    }

    /// One line, cut short when it's long
    private static func shortened(_ text: String) -> String {
        let limit = attributeTextLimit
        let start = text.prefix(limit + 1).split(whereSeparator: \.isNewline).joined(separator: " ")
        return start.count > limit ? String(start.prefix(limit)) + "…" : start
    }
}
