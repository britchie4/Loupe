import AppKit
@preconcurrency import ApplicationServices

/// What a search of the inspected app turned up, and whether it got through the whole app
struct ElementFindResult: Sendable {
    enum Ending: Equatable, Sendable {
        /// Looked at everything
        case finished
        /// Found as many matches as were asked for
        case limitReached
        case outOfTime
        /// The app has more elements than one search looks at
        case tooManyElements
        /// The app stopped answering: it's busy, hung or paused in the debugger
        case notResponding
    }

    var matches: [AXElementInfo] = []
    /// How many elements the search looked at
    var examined = 0
    var ending = Ending.finished
}

/// Searches the inspected app for elements by name, for agents. Reads only.
enum ElementFinder {
    /// Long enough for a large app, short enough that the agent isn't left waiting
    static let timeLimit: Duration = .seconds(15)
    static let maxExamined = 10_000
    static let maxDepth = 40

    /// What the search reads from each element, in one request. Role first.
    private static let attributes = [
        kAXRoleAttribute, kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXHelpAttribute, kAXValueAttribute, kAXChildrenAttribute,
    ]

    /// Find elements whose name, identifier, description, help or value contains the query
    /// (case-insensitive), optionally limited to one role
    /// - Parameters:
    ///   - query: Text to look for; empty matches every element (use with a role)
    ///   - role: An exact AX role such as "AXButton", or nil for any
    ///   - limit: Most matches to return
    static func find(
        _ query: String,
        role: String?,
        limit: Int,
        in app: AXUIElement,
        timeLimit: Duration = timeLimit,
        maxExamined: Int = maxExamined
    ) -> ElementFindResult {
        let reader = AXReader(timeLimit: timeLimit)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = ElementFindResult()

        // Windows first. The menu bar holds hundreds of items, so it waits until they're done.
        let windows = reader.windows(of: app)
        let others = reader.children(of: app).filter { child in !windows.contains { CFEqual($0, child) } }

        for start in [windows, others] {
            var queue = start.map { (element: $0, depth: 1) }
            var index = 0
            while index < queue.count, reader.stop == nil {
                guard result.matches.count < limit else {
                    result.ending = .limitReached
                    return result
                }
                guard result.examined < maxExamined else {
                    result.ending = .tooManyElements
                    return result
                }
                let (element, depth) = queue[index]
                index += 1
                result.examined += 1

                let values = reader.values(element, attributes)
                guard values.count == attributes.count else { continue }
                if let elementRole = values[0] as? String, role == nil || elementRole == role {
                    // The identifier without action names like `menuAction:`, which every SwiftUI
                    // menu item reports and would match any search for "menu" or "action"
                    let names = [ElementFingerprint.developerIdentifier(values[1] as? String)]
                        + values[2...5].map { $0 as? String }
                    if needle.isEmpty || names.contains(where: { $0?.lowercased().contains(needle) == true }),
                       let info = reader.info(for: element) {
                        result.matches.append(info)
                    }
                }
                if depth < maxDepth, let children = values[6] as? [AXUIElement] {
                    queue.append(contentsOf: children.map { ($0, depth + 1) })
                }
            }
        }

        switch reader.stop {
        case .notResponding: result.ending = .notResponding
        case .outOfTime: result.ending = .outOfTime
        case nil: result.ending = .finished
        }
        return result
    }
}
