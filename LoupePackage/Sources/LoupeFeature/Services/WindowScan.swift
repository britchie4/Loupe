import AppKit
@preconcurrency import ApplicationServices

/// Reads what a window has on screen while a box is dragged over it. Reads only, and off the
/// main thread, so a slow app can't make the box stutter.
///
/// It reads what the box touches first and the rest of the window after that. So the highlight
/// keeps up even in an app with thousands of elements, and when the box is let go there's little
/// left to wait for (see `settle`).
final class WindowScan: @unchecked Sendable {
    /// Long enough for a very large window; the box usually ends long before
    static let timeLimit: Duration = .seconds(10)
    static let maxVisited = 12_000
    static let maxDepth = 60
    /// How often the highlight can change as more is read
    private static let updateInterval: Duration = .milliseconds(30)

    private let lock = NSLock()
    private var contents = WindowContents()
    private var box: CGRect
    /// The box that everything it touches has been read for
    private var settledBox: CGRect?
    private var isFinished = false
    private var isCancelled = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Start reading the window under a point
    /// - Parameters:
    ///   - app: The inspected app
    ///   - start: Where the drag started (AX coordinates)
    ///   - onUpdate: Called on the main thread as more is read
    init(app: AXUIElement, start: CGPoint, onUpdate: @escaping @MainActor @Sendable () -> Void) {
        box = BoxRules.box(from: start, to: start)
        let app = UncheckedElement(element: app)
        AXWork.live.async { [self] in
            read(app.element, start: start) { Task { @MainActor in onUpdate() } }
        }
    }

    // MARK: From the main thread

    /// What the box catches right now, from what's been read so far
    func caught(by box: CGRect) -> [WindowContents.Item] {
        lock.withLock {
            self.box = box
            return contents
        }.caught(by: box)
    }

    /// Wait until everything a box touches has been read, so what it catches won't change.
    /// Gives up on an app that's too slow, which leaves whatever has been read by then.
    func settle(for box: CGRect, within limit: Duration = .seconds(2)) async {
        let giveUp = Task {
            try await Task.sleep(for: limit)
            cancel()
        }
        defer { giveUp.cancel() }
        await withCheckedContinuation { continuation in
            let isDone = lock.withLock {
                self.box = box
                if isFinished || isCancelled || settledBox == box { return true }
                waiting.append(continuation)
                return false
            }
            if isDone { continuation.resume() }
        }
    }

    /// Stop reading. What was read so far can still be asked for.
    func cancel() {
        let waiting = lock.withLock {
            isCancelled = true
            return takeWaiting()
        }
        waiting.forEach { $0.resume() }
    }

    private func takeWaiting() -> [CheckedContinuation<Void, Never>] {
        defer { waiting = [] }
        return waiting
    }

    // MARK: Reading

    /// An element still to be read
    private struct Node {
        let element: AXUIElement
        /// The part of the screen it can show in: its window, less what scroll areas hide
        let clip: CGRect
        /// Where it should be: the visible part of the row or container it's in. Unknown for the
        /// first element, and inside containers that report no size.
        let area: CGRect?
        let row: Int?
        let depth: Int

        /// The box may touch something in it, so it's read before what the box can't reach
        func isNear(_ box: CGRect) -> Bool { area.map { $0.intersects(box) } ?? true }
    }

    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ]

    private func read(_ app: AXUIElement, start: CGPoint, onUpdate: () -> Void) {
        let reader = AXReader(timeLimit: Self.timeLimit)
        var near: [Node] = []
        /// Out of the box's reach for now
        var far: [Node] = []
        var title: AXUIElement?
        if let root = Self.window(at: start, in: app, reader: reader) {
            near = [Node(element: root, clip: .infinite, area: nil, row: nil, depth: 0)]
            title = reader.element(root, kAXTitleUIElementAttribute)
        }

        var visited = 0
        var lastBox = CGRect.null
        var lastUpdate = ContinuousClock.now
        var hasUpdate = false

        while reader.stop == nil, visited < Self.maxVisited {
            let (box, isCancelled) = lock.withLock { (self.box, self.isCancelled) }
            guard !isCancelled else { return }
            if box != lastBox {
                // The box moved, so it may reach things it didn't before
                lastBox = box
                near += far.filter { $0.isNear(box) }
                far.removeAll { $0.isNear(box) }
            }
            if near.isEmpty {
                didSettle(for: box)
                if hasUpdate {
                    onUpdate()
                    hasUpdate = false
                }
            }
            guard let node = near.popLast() ?? far.popLast() else { break }
            visited += 1

            let more = visit(node, title: title, reader: reader)
            near += more.filter { $0.isNear(box) }
            far += more.filter { !$0.isNear(box) }

            hasUpdate = true
            let now = ContinuousClock.now
            if now - lastUpdate >= Self.updateInterval {
                lastUpdate = now
                hasUpdate = false
                onUpdate()
            }
        }

        let waiting = lock.withLock {
            isFinished = true
            return takeWaiting()
        }
        onUpdate()
        waiting.forEach { $0.resume() }
    }

    private func didSettle(for box: CGRect) {
        let waiting = lock.withLock {
            // The box may have moved on while this was being worked out
            guard self.box == box else { return [CheckedContinuation<Void, Never>]() }
            settledBox = box
            return takeWaiting()
        }
        waiting.forEach { $0.resume() }
    }

    /// Read one element, and note it if a box could catch it
    /// - Parameter title: The window's title
    /// - Returns: What's inside it, still to be read
    private func visit(_ node: Node, title: AXUIElement?, reader: AXReader) -> [Node] {
        var inside: [Node] = []
        defer {
            if let row = node.row { lock.withLock { contents.didRead(inRow: row, found: inside.count) } }
        }

        let values = reader.values(node.element, Self.attributes)
        guard values.count == Self.attributes.count, let role = values[0] as? String,
              !BoxRules.passedOver.contains(role),
              // A sheet or popover on top of the window isn't part of it
              node.depth == 0 || !BoxRules.windows.contains(role) else { return [] }

        let frame = AXReader.frame(position: values[6], size: values[7])
        let isSized = frame.map { $0.width > 0 && $0.height > 0 } ?? false
        var visible = isSized ? frame!.intersection(node.clip) : .null
        let isShowing = !visible.isNull && visible.width >= 1 && visible.height >= 1
        // Scrolled out of view, and so is everything in it
        if isSized, !isShowing { return [] }

        func item(_ id: Int, row: Int?) -> WindowContents.Item {
            WindowContents.Item(
                id: id,
                element: UncheckedElement(element: node.element),
                role: role,
                subrole: values[1] as? String,
                identifier: ElementFingerprint.developerIdentifier(values[2] as? String),
                title: values[3] as? String,
                description: values[4] as? String,
                value: values[5] as? String,
                frame: frame ?? .zero,
                visibleFrame: visible,
                row: row
            )
        }

        if BoxRules.onePiece.contains(role) {
            // Text with no words shows nothing
            let isBlank = role == kAXStaticTextRole && ElementKind.visibleText(
                title: values[3] as? String, description: values[4] as? String, value: values[5] as? String, identifier: nil
            ) == nil
            guard isShowing, !isBlank else { return [] }
            // macOS gives a window's title all the free room in the toolbar. A box around the
            // toolbar's buttons shouldn't catch it without coming near its words.
            if let title, CFEqual(node.element, title), let text = values[5] as? String {
                visible = reader.frameOfWords(text, in: node.element, frame: visible) ?? visible
            }
            lock.withLock { contents.add { item($0, row: node.row) } }
            return []
        }

        let children = node.depth < Self.maxDepth ? reader.shownChildren(of: node.element, role: role) : []
        var row = node.row
        if role == kAXRowRole, row == nil, isShowing {
            // Its children count as unread until they're visited
            row = lock.withLock { contents.addRow(unread: children.count) { item($0, row: nil) } }
        } else if children.isEmpty, isShowing, role != kAXRowRole,
                  ElementKind.accessibleName(title: values[3] as? String, description: values[4] as? String) != nil {
            // Drawn by the app itself, with a name but no parts, such as a chart or a custom control
            lock.withLock { contents.add { item($0, row: node.row) } }
        }

        // A scroll area hides whatever is scrolled past its edges
        let clip = isSized && (role == kAXScrollAreaRole || node.depth == 0) ? visible : node.clip
        // A row is read as a whole, since the box may have caught all of it
        let area = row != nil && node.row != nil ? node.area : (isSized ? visible : nil)
        inside = children.map { Node(element: $0, clip: clip, area: area, row: row, depth: node.depth + 1) }
        return inside
    }

    /// The window, sheet or popover at a point
    private static func window(at point: CGPoint, in app: AXUIElement, reader: AXReader) -> AXUIElement? {
        var current = reader.element(at: point, in: app)
        var steps = 0
        while let element = current, steps <= maxDepth {
            if let role = reader.string(element, kAXRoleAttribute), BoxRules.windows.contains(role) { return element }
            current = reader.element(element, kAXParentAttribute)
            steps += 1
        }
        return reader.mainWindow(of: app)
    }
}
