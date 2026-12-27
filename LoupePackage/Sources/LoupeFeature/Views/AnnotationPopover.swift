import SwiftUI

extension Notification.Name {
    static let loupePopoverReadyForFocus = Notification.Name("loupePopoverReadyForFocus")
}

/// What the note window shows about the elements a note is attached to.
/// Built from live elements (new note) or from a saved note (existing note).
struct NoteElementSummary {
    /// One of several elements, by the words on it
    struct Element: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    /// Plain-language kind and app, e.g. "Menu in TextEdit"
    let kindLine: String
    /// The words on the element, e.g. "\"Regular\"", or the kind when it has none. For several
    /// elements, how many there are, e.g. "3 buttons".
    let nameLine: String
    /// Technical details for the Details section (raw accessibility names, for developers)
    let details: [(label: String, value: String)]
    /// Every element, when the note is about several
    let elements: [Element]
    /// The ids of what the note is about, one or several
    let elementIDs: Set<UUID>

    var isGroup: Bool { !elements.isEmpty }

    init(element: AXElementInfo, appName: String?) {
        self.init(elements: [NoteElement(element)], appName: appName)
    }

    init(annotation: Annotation) {
        self.init(elements: annotation.elements, appName: annotation.appName)
    }

    init(elements: [NoteElement], appName: String?) {
        elementIDs = Set(elements.map(\.id))
        let place = appName.flatMap { $0.isEmpty ? nil : " in \($0)" } ?? ""
        if elements.count > 1 {
            kindLine = "Selected\(place)"
            nameLine = elements.displayLabel(style: .humanized)
            details = elements.map { (ElementKind.name(forRole: $0.role), $0.displayLabel(style: .technical)) }
            self.elements = elements.map { element in
                Element(id: element.id, name: element.visibleText ?? ElementKind.name(forRole: element.role))
            }
            return
        }

        self.elements = []
        let role = elements.first?.role ?? ""
        let kind = ElementKind.name(forRole: role)
        kindLine = "\(kind)\(place)"
        nameLine = elements.first?.visibleText.map { "\u{201C}\($0)\u{201D}" } ?? kind

        var rows: [(label: String, value: String)] = [("Role", role)]
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { rows.append((label, value)) }
        }
        add("Identifier", elements.first?.identifier)
        add("Title", elements.first?.title)
        add("Description", elements.first?.description)
        add("Value", elements.first?.value)
        add("Text", elements.first?.textInside?.joined(separator: ", "))
        add("Path", elements.first?.hierarchyPath.map(\.annotatedString).joined(separator: " > "))
        details = rows
    }
}

/// Shared between the note window and its panel controller: the note, what the user has typed
/// (which makes the window hold on to clicks elsewhere), and the window's size.
@MainActor
final class NoteWindowState: ObservableObject {
    /// What the note is about, which changes as elements are added and removed
    @Published var summary: NoteElementSummary
    /// The saved note on show, or nil for a new one. Replaced when it changes outside the window
    /// (an agent replied or marked it done), so the open window keeps up.
    @Published var note: Annotation?
    /// What's typed and not saved yet
    @Published var text: NoteText {
        didSet { if text != oldValue { onTextChange?() } }
    }
    /// The note's elements that Loupe can't find on screen right now
    @Published var missingElementIDs: Set<UUID> = []
    /// Which edge of the window stays where it is while the note gets taller or shorter: the
    /// bottom one, or the top one
    @Published var keepsBottomEdge = false
    /// The note is on its way to a new height until then
    private(set) var resizeEnd = Date.distantPast
    var onSizeChange: ((CGSize) -> Void)?
    var onTextChange: (() -> Void)?

    /// Closing the window would lose something the user typed
    var hasUnsavedText: Bool { text.isUnsaved(comparedTo: note?.text) }

    init(summary: NoteElementSummary, note: Annotation? = nil, text: NoteText = NoteText()) {
        self.summary = summary
        self.note = note
        self.text = text
    }

    /// Make a change that can make the note taller or shorter, and let it get there smoothly
    func resizeSmoothly(_ change: () -> Void) {
        resizeEnd = Date(timeIntervalSinceNow: AnnotationPopover.resizeAnimationDuration)
        withAnimation(.smooth(duration: AnnotationPopover.resizeAnimationDuration), change)
    }
}

/// The note window: write a new note, or follow the conversation on an existing one
struct AnnotationPopover: View {
    enum Mode {
        /// `canPickMore` when elements can be added by ⌘-clicking them in the app
        case new(canPickMore: Bool, onRemoveElement: (UUID) -> Void, onAdd: (String) -> Void)
        case existing(
            onEdit: (String) -> Annotation?,
            onReply: (String) -> Annotation?,
            onDelete: () -> Void
        )
    }

    let mode: Mode
    /// Called with the element whose name the pointer is over, or nil when it leaves
    let onPointAtElement: (UUID?) -> Void
    let onClose: () -> Void
    @ObservedObject var windowState: NoteWindowState

    @State private var showDetails = false
    @State private var threadHeight: CGFloat = 0
    @FocusState private var focus: NoteText.Field?

    /// Tallest the conversation gets before it scrolls
    private let maxThreadHeight: CGFloat = 340

    /// How round the window's corners are on macOS 26+, for the glass and the window alike
    static let cornerRadius: CGFloat = 16

    /// How long the window takes to open or close a section, like the details
    static let resizeAnimationDuration: Double = 0.22

    private var summary: NoteElementSummary { windowState.summary }
    private var note: Annotation? { windowState.note }
    private var isEditing: Bool { windowState.text.edit != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if summary.isGroup {
                ElementChips(
                    elements: summary.elements,
                    missingIDs: windowState.missingElementIDs,
                    onRemove: onRemoveElement,
                    onPointAt: onPointAtElement
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
                .transition(.opacity)
            }
            if showDetails {
                detailsView
                    .transition(.opacity)
            }
            if let missingText {
                missingElementNotice(missingText)
                    .transition(.opacity)
            }
            Divider().opacity(0.6)
            if let note {
                thread(for: note)
                Divider().opacity(0.6)
                composer(for: note)
                Divider().opacity(0.6)
                footer
            } else {
                newNoteBody
            }
        }
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .popoverBackground()
        .tint(Color.loupeAccentStrong)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            windowState.onSizeChange?(size)
        }
        // The window gets its new height at once, and the note gets there smoothly. Until then
        // the note stays at the edge of the window that doesn't move. (Left alone, SwiftUI puts
        // it in the middle, so it jumped by half the difference and slid back.)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: windowState.keepsBottomEdge ? .bottom : .top)
        .onChange(of: focus) {
            if let focus { windowState.text.field = focus }
        }
        .onReceive(NotificationCenter.default.publisher(for: .loupePopoverReadyForFocus)) { _ in
            let target = initialFocus
            focus = target
            // Defensive retry: if SwiftUI silently drops the focus assignment
            // (e.g. view not yet in responder chain), try again after a short delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                if focus != target {
                    focus = target
                }
            }
        }
    }

    // MARK: Header

    private var attention: NoteAttention? {
        note.map(NoteAttention.init(note:))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(summary.kindLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(summary.nameLine)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 4)
            if let attention {
                StatusLabel(attention: attention)
            }
            Button {
                windowState.resizeSmoothly { showDetails.toggle() }
            } label: {
                Image(systemName: showDetails ? "info.circle.fill" : "info.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(showDetails ? "Hide details" : "Show details")
            .accessibilityLabel(showDetails ? "Hide element details" : "Show element details")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var detailsView: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(summary.details.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 8) {
                    Text(row.label)
                        .foregroundStyle(.tertiary)
                        .frame(width: 64, alignment: .trailing)
                    Text(row.value)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var missingText: String? {
        let missing = windowState.missingElementIDs.count
        guard missing > 0 else { return nil }
        if summary.isGroup, missing < summary.elements.count {
            return "Loupe can't find \(missing) of these elements on screen right now."
        }
        let what = summary.isGroup ? "these elements" : "this element"
        let whatNow = if note != nil {
            summary.isGroup ? "The note's badge shows where they were last seen." : "Its badge shows where it was last seen."
        } else {
            canPickMore ? "You can still add the note, or ⌘-click another element." : "You can still add the note."
        }
        return "Loupe can't find \(what) on screen right now. \(whatNow)"
    }

    /// Shown while Loupe can't find some of what the note is about, for example after an agent
    /// removed or renamed it, or while the app shows a different screen. Goes away when it turns
    /// up again.
    private func missingElementNotice(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "eye.slash")
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
    }

    // MARK: New note

    private var canPickMore: Bool {
        if case .new(let canPickMore, _, _) = mode { return canPickMore }
        return false
    }

    /// nil for a saved note, whose elements stay as they are
    private var onRemoveElement: ((UUID) -> Void)? {
        if case .new(_, let onRemoveElement, _) = mode { return onRemoveElement }
        return nil
    }

    private var newNoteBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            inputField("What should change?", text: $windowState.text.newNote, lines: 3...6)
                .focused($focus, equals: .newNote)
            HStack {
                if canPickMore {
                    Text(summary.isGroup ? "⌘-click to add or remove" : "⌘-click to add more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Command-click elements in the app to add or remove them")
                }
                Spacer()
                Button("Cancel") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    if case .new(_, _, let onAdd) = mode { onAdd(windowState.text.newNote) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(windowState.text.newNote.isBlank)
            }
            // While the note grows, the hint's new words would already show where they end up
            .geometryGroup()
        }
        .padding(14)
    }

    // MARK: Conversation

    private func thread(for note: Annotation) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                userNoteMessage(note)
                ForEach(note.replies) { reply in
                    MessageBubble(
                        author: reply.author == .agent ? "Agent" : "You",
                        time: reply.createdAt,
                        isMine: reply.author == .user
                    ) {
                        Text(reply.text)
                    }
                }
                if note.replies.isEmpty, note.status == .pending {
                    Text("No agent has picked this up yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { threadHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(max(threadHeight, 1), maxThreadHeight))
    }

    @ViewBuilder
    private func userNoteMessage(_ note: Annotation) -> some View {
        MessageBubble(
            author: "You",
            time: note.createdAt,
            isMine: true,
            action: isEditing ? nil : ("Edit", { startEditing(note) })
        ) {
            if isEditing {
                VStack(alignment: .trailing, spacing: 8) {
                    inputField("What should change?", text: editedText, lines: 2...6)
                        .focused($focus, equals: .edit)
                    HStack(spacing: 8) {
                        Button("Cancel") { windowState.text.edit = nil }
                            .controlSize(.small)
                        Button("Save") { saveEdit() }
                            .controlSize(.small)
                            .keyboardShortcut(.defaultAction)
                            .disabled(editedText.wrappedValue.isBlank)
                    }
                }
            } else {
                Text(note.text)
            }
        }
    }

    // MARK: Reply box

    private func composer(for note: Annotation) -> some View {
        let isClosed = !note.status.isOpen
        let placeholder: String
        if isClosed {
            placeholder = "Add a follow-up to reopen"
        } else if attention == .questionForYou {
            placeholder = "Answer the agent"
        } else {
            placeholder = "Add more detail"
        }

        return HStack(alignment: .bottom, spacing: 8) {
            inputField(placeholder, text: $windowState.text.reply, lines: 1...5)
                .focused($focus, equals: .reply)
            let send = Button(isClosed ? "Reopen" : "Send") { sendReply() }
                .disabled(windowState.text.reply.isBlank)
            if isEditing {
                send
            } else {
                send.keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack {
            Button("Delete note", role: .destructive) {
                if case .existing(_, _, let onDelete) = mode { onDelete() }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red.opacity(0.85))
            Spacer()
            Button("Close") { onClose() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: Pieces

    private func inputField(_ placeholder: String, text: Binding<String>, lines: ClosedRange<Int>) -> some View {
        TextField(placeholder, text: text, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(lines)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )
    }

    // MARK: Actions

    private var initialFocus: NoteText.Field? {
        // Back in the box where something was left half-written
        if windowState.hasUnsavedText, let field = windowState.text.field { return field }
        guard let note else { return .newNote }
        return NoteAttention(note: note).focusesReply ? .reply : nil
    }

    private var editedText: Binding<String> {
        Binding(
            get: { windowState.text.edit ?? "" },
            // The box can still report its text as it goes away, which shouldn't bring it back
            set: { if isEditing { windowState.text.edit = $0 } }
        )
    }

    private func startEditing(_ note: Annotation) {
        windowState.text.edit = note.text
        DispatchQueue.main.async { focus = .edit }
    }

    private func saveEdit() {
        guard case .existing(let onEdit, _, _) = mode, let text = windowState.text.edit, !text.isBlank else { return }
        if let updated = onEdit(text) { windowState.note = updated }
        windowState.text.edit = nil
    }

    private func sendReply() {
        let text = windowState.text.reply
        guard case .existing(_, let onReply, _) = mode, !text.isBlank else { return }
        if let updated = onReply(text) { windowState.note = updated }
        windowState.text.reply = ""
        focus = .reply
    }
}

// MARK: - Message bubble

/// One message in a note's conversation: who wrote it, when, and the text
private struct MessageBubble<Content: View>: View {
    let author: String
    let time: Date
    let isMine: Bool
    var action: (label: String, perform: () -> Void)? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(author)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(Self.timeLabel(time))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                if let action {
                    Button(action.label, action: action.perform)
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(Color.loupeAccentText)
                }
            }
            content
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isMine ? Color.loupeAccent.opacity(0.16) : Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(isMine ? Color.loupeAccent.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
                )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(author), \(Self.timeLabel(time))")
    }

    static func timeLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

// MARK: - Status label

/// The colored label in the header that says what the note needs
private struct StatusLabel: View {
    let attention: NoteAttention

    private var color: Color {
        switch attention {
        case .waiting, .agentWorking: return .loupeAccentText
        case .questionForYou, .agentReplied: return .blue
        case .done: return .green
        case .dismissed: return .secondary
        }
    }

    var body: some View {
        Text(attention.label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.18)))
            .fixedSize()
            .accessibilityLabel("Status: \(attention.label)")
    }
}

extension View {
    /// Liquid Glass behind the note window on macOS 26+; nothing on earlier versions,
    /// where the panel's own layer draws the background
    @ViewBuilder
    func popoverBackground() -> some View {
        if #available(macOS 26.0, *) {
            let shape = RoundedRectangle(cornerRadius: AnnotationPopover.cornerRadius, style: .continuous)
            // The glass casts a soft shadow of its own just past its edge. The window cut that
            // off square, and macOS then traced the window's shadow around the square corners.
            self.glassEffect(.regular, in: shape)
                .clipShape(shape)
        } else {
            self
        }
    }
}

// MARK: - Popover Panel

/// Custom NSPanel subclass for popover-style presentation without a caret
final class PopoverPanel: NSPanel {
    /// Called the first time typing goes to the window
    var onFirstKey: (() -> Void)?
    /// Called when typing goes to another window
    var onLostKey: (() -> Void)?
    /// Called after every event the app handles, such as a key press, before the screen is drawn
    var onUpdate: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        // Cleared first, because it can ask for the keyboard again. The window doesn't get it while
        // the Mac is locked, and then this would go round and round until Loupe crashes.
        let action = onFirstKey
        onFirstKey = nil
        action?()
    }

    override func resignKey() {
        super.resignKey()
        onLostKey?()
    }

    override func update() {
        super.update()
        onUpdate?()
    }

    override func cancelOperation(_ sender: Any?) {
        // Handle Escape key
        close()
    }
}

/// Custom NSView subclass that accepts first mouse to ensure clicks work
/// immediately when the panel appears, even if it's not yet the key window.
private class FirstMouseView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        // Critical: Return true to accept mouse clicks even when panel isn't key window
        // Without this, borderless panels may ignore the first click
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let subviews (the SwiftUI hosting view) handle the hit test
        // This ensures mouse events reach the actual controls
        return super.hitTest(point)
    }
}

/// Controller for managing the annotation popover presentation using a borderless panel
@MainActor
final class AnnotationPopoverController {
    private var panel: PopoverPanel?
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var onDismissCallback: (() -> Void)?
    /// What's in the open note window, and its size
    private var windowState: NoteWindowState?
    /// Whether the cursor goes into a text box when the window opens
    private var focusesOnOpen = true
    /// The content's latest reported size, kept even before the panel exists so the panel
    /// can catch up with a size reported while it was being created
    private var lastContentSize: CGSize?
    /// Keeps the open note window's SwiftUI content alive
    private var hostingController: NSViewController?
    /// Keeps typing in the open note when the inspected app is clicked
    private var keyboard: NoteKeyboard?
    private var wiggleTask: Task<Void, Never>?
    /// Where the window sits when it isn't shaking
    private var restingX: CGFloat?
    /// Which side of what the note is about the window is on
    private var edge = NSRectEdge.maxX
    /// Hold the content to the top or the bottom of the window. One of them is on.
    private var topPin: NSLayoutConstraint?
    private var bottomPin: NSLayoutConstraint?
    private var inspectedApp: pid_t
    /// The saved note the open window is showing; nil for a new note or when nothing is open
    private(set) var shownNoteID: UUID?
    /// The open window is for a new note that can take more elements
    private(set) var takesMoreElements = false
    /// Elements can be added to the note right now
    var canPickMore: Bool { takesMoreElements && !isSetAside }
    /// The window is out of sight while the person uses another app, with everything in it kept
    /// as they left it
    private(set) var isSetAside = false
    /// Asked about a ⌘-click or ⇧-click that went to another app: whether it was meant for the
    /// note, given where it was on screen
    var takesMissedPick: ((NSPoint) -> Bool)?
    /// Called when something is typed, and when the window closes
    var onTextChange: (() -> Void)?

    /// What's typed in the open note, if closing it would lose something
    var unsavedText: NoteText? { windowState.flatMap { $0.hasUnsavedText ? $0.text : nil } }

    /// - Parameter inspectedApp: The process ID of the app the notes are about
    init(inspectedApp: pid_t) {
        self.inspectedApp = inspectedApp
    }

    /// The note window sits one level above the toolbar, so the toolbar can never cover
    /// the note's text or buttons
    static let panelLevel = NSWindow.Level(rawValue: FloatingToolbarWindowController.windowLevel.rawValue + 1)

    /// Spacing between element and panel edge
    private let panelOffset: CGFloat = 8

    /// Show the window for writing a new note on an element, or on several
    /// - Parameters:
    ///   - elementFrame: The frame of the element, or around all of them, in screen coordinates
    ///     (AppKit: origin at bottom-left)
    ///   - preferredEdge: Which edge of the element to attach the window to
    ///   - summary: What to show about the elements
    ///   - canPickMore: Whether more elements can be added while the note is written
    ///   - unfinished: What was typed before, for a note that was left half-written. The window
    ///     then starts out set aside, and `bringBack()` shows it.
    ///   - onRemoveElement: Called when the user takes one of several elements off the note
    ///   - onPointAtElement: Called when the pointer is over an element's name, or leaves it (nil)
    ///   - onAdd: Called with the note's text when the user adds it
    ///   - onDismiss: Called when the window closes
    func showNewNote(
        forElementFrame elementFrame: NSRect,
        preferredEdge: NSRectEdge,
        summary: NoteElementSummary,
        canPickMore: Bool = false,
        unfinished: NoteText? = nil,
        onRemoveElement: @escaping (UUID) -> Void = { _ in },
        onPointAtElement: @escaping (UUID?) -> Void = { _ in },
        onAdd: @escaping (String) -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        present(
            forElementFrame: elementFrame,
            preferredEdge: preferredEdge,
            state: NoteWindowState(summary: summary, text: unfinished ?? NoteText()),
            isUnfinished: unfinished != nil,
            focusesOnOpen: true,
            onPointAtElement: onPointAtElement,
            onDismiss: onDismiss
        ) { [weak self] in
            .new(canPickMore: canPickMore, onRemoveElement: onRemoveElement, onAdd: { text in
                onAdd(text)
                self?.dismiss()
            })
        }
        takesMoreElements = canPickMore
    }

    /// Show what the new note is about after elements were added or removed
    func elementsDidChange(_ summary: NoteElementSummary) {
        windowState?.resizeSmoothly { windowState?.summary = summary }
        fitWindow()
    }

    /// Show a saved note as a conversation the user can reply to, edit, or delete
    /// - Parameters:
    ///   - unfinished: A reply or an edit that was left half-written. The window then starts out
    ///     set aside, and `bringBack()` shows it.
    ///   - onPointAtElement: Called when the pointer is over an element's name, or leaves it (nil)
    ///   - onEdit: Saves new text for the user's note and returns the updated note
    ///   - onReply: Adds the user's reply and returns the updated note
    ///   - onDelete: Deletes the note (the window then closes)
    func showNote(
        _ note: Annotation,
        forElementFrame elementFrame: NSRect,
        preferredEdge: NSRectEdge,
        summary: NoteElementSummary,
        unfinished: NoteText? = nil,
        onPointAtElement: @escaping (UUID?) -> Void = { _ in },
        onEdit: @escaping (String) -> Annotation?,
        onReply: @escaping (String) -> Annotation?,
        onDelete: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        present(
            forElementFrame: elementFrame,
            preferredEdge: preferredEdge,
            state: NoteWindowState(summary: summary, note: note, text: unfinished ?? NoteText()),
            isUnfinished: unfinished != nil,
            focusesOnOpen: unfinished != nil || NoteAttention(note: note).focusesReply,
            onPointAtElement: onPointAtElement,
            onDismiss: onDismiss
        ) { [weak self] in
            .existing(
                onEdit: onEdit,
                onReply: onReply,
                onDelete: {
                    onDelete()
                    self?.dismiss()
                }
            )
        }
        shownNoteID = note.id
    }

    /// The saved note whose window is on screen, if any. Not one that's set aside, so a question
    /// from an agent still sends a notification.
    var openNoteID: UUID? { isSetAside ? nil : shownNoteID }

    /// Whether a note window is open, and not on its way out. One that's set aside still is.
    var isOpen: Bool { panel != nil }

    /// Tell the open note window which of its elements Loupe can't find
    /// - Parameter missingIDs: Every element with a note that can't be found right now, and any
    ///   on the note being written. A note's first element goes by the note's id.
    func elementsMissingDidChange(_ missingIDs: Set<UUID>) {
        guard let windowState else { return }
        let missing = missingIDs.intersection(windowState.summary.elementIDs)
        guard windowState.missingElementIDs != missing else { return }
        windowState.resizeSmoothly { windowState.missingElementIDs = missing }
        fitWindow()
    }

    /// Bring the open note window up to date after notes changed outside it, for example
    /// when an agent replied or marked the note done. Closes the window if its note is gone.
    func notesDidChange(_ notes: [Annotation]) {
        guard let id = shownNoteID else { return }
        if let note = notes.first(where: { $0.id == id }) {
            guard windowState?.note != note else { return }
            windowState?.note = note
            fitWindow()
        } else {
            dismiss()
        }
    }

    /// Build the note window's panel
    static func makePanel(contentRect: NSRect) -> NSPanel { makePopoverPanel(contentRect: contentRect) }

    private static func makePopoverPanel(contentRect: NSRect) -> PopoverPanel {
        // .nonactivatingPanel lets the panel become key (accept keyboard input) without
        // requiring the app to be active. This is critical because the overlay window's
        // click monitor consumes mouse events before they reach the window, so macOS
        // doesn't register user interaction and NSApp.activate() is silently declined.
        let panel = PopoverPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true  // Stay above other windows
        // Set the level after isFloatingPanel, which resets it to the plain floating level
        // (below the toolbar, which then drew over the note's buttons)
        panel.level = panelLevel
        // On every space, like the overlay and the toolbar. A note that was set aside comes back
        // as the app does, when macOS may still be sliding over to the app's space.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.becomesKeyOnlyIfNeeded = false  // Always become key when clicked
        panel.hidesOnDeactivate = false  // Stay visible when app loses focus
        return panel
    }

    private func present(
        forElementFrame elementFrame: NSRect,
        preferredEdge: NSRectEdge,
        state: NoteWindowState,
        isUnfinished: Bool,
        focusesOnOpen: Bool,
        onPointAtElement: @escaping (UUID?) -> Void,
        onDismiss: (() -> Void)?,
        mode makeMode: () -> AnnotationPopover.Mode
    ) {
        // Dismiss any existing panel immediately (no animation when replacing)
        dismiss(animated: false)

        self.onDismissCallback = onDismiss
        self.focusesOnOpen = focusesOnOpen
        edge = preferredEdge

        // Note: Glassmorphism dim overlay removed - NSVisualEffectView with .behindWindow
        // covering all screens causes WindowServer hangs. The modal behavior (wiggle on
        // click-outside, Escape to dismiss) works without the visual dim effect.

        lastContentSize = nil
        state.keepsBottomEdge = preferredEdge == .minY
        state.onSizeChange = { [weak self] size in
            self?.lastContentSize = size
            // Before it's drawn, so it doesn't jump there
            self?.holdToStillEdge(toFit: size)
            // Resize after the current layout pass. Resizing the window in the middle of
            // SwiftUI's layout makes AppKit apply the size change twice, which leaves the
            // content taller than the window and the note's top cropped.
            DispatchQueue.main.async { [weak self] in
                guard let self, let latest = self.lastContentSize else { return }
                self.resizePanel(toFit: latest)
            }
        }
        state.onTextChange = { [weak self] in self?.onTextChange?() }
        self.windowState = state

        // Create the SwiftUI content
        let content = AnnotationPopover(
            mode: makeMode(),
            onPointAtElement: onPointAtElement,
            onClose: { [weak self] in
                self?.dismiss()
            },
            windowState: state
        )

        // The hosting view takes the content's own height and hangs from the top of the window, or
        // stands on the bottom, whichever stays put. So when the content grows or shrinks it never
        // shifts while the window catches up.
        // (The window itself is sized by resizePanel; the hosting view doesn't resize it.)
        let hostingController = NSHostingController(rootView: content)
        hostingController.sizingOptions = [.intrinsicContentSize]
        let measured = hostingController.view.intrinsicContentSize
        let contentSize = NSSize(width: ceil(measured.width), height: ceil(measured.height))

        // Calculate panel position based on preferred edge and element frame
        let panelOrigin = calculatePanelOrigin(
            elementFrame: elementFrame,
            contentSize: contentSize,
            preferredEdge: preferredEdge
        )

        let panel = Self.makePopoverPanel(contentRect: NSRect(origin: panelOrigin, size: contentSize))
        panel.onLostKey = { [weak self] in
            // Once the window is done giving it up
            DispatchQueue.main.async { self?.keyboard?.noteLostKeyboard() }
        }

        panel.onUpdate = { [weak self] in self?.fitWindow() }

        // Wrap the hosting view in a FirstMouseView to ensure clicks work immediately
        let hostingView = hostingController.view
        let firstMouseContainer = FirstMouseView()
        firstMouseContainer.wantsLayer = true
        firstMouseContainer.addSubview(hostingView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.leadingAnchor.constraint(equalTo: firstMouseContainer.leadingAnchor).isActive = true
        topPin = hostingView.topAnchor.constraint(equalTo: firstMouseContainer.topAnchor)
        bottomPin = hostingView.bottomAnchor.constraint(equalTo: firstMouseContainer.bottomAnchor)
        hold(toBottomEdge: state.keepsBottomEdge)

        // The container stays the window's content view (so the window keeps it at the window's
        // size) and the hosting view is pinned inside it. Setting contentViewController here
        // would swap the container out and leave the note shifted and cropped as it resizes.
        panel.contentView = firstMouseContainer
        self.hostingController = hostingController  // Retain the hosting controller

        // IMPORTANT: Setting contentView can change the frame, so explicitly set it again
        // to ensure the panel is positioned at our calculated origin
        panel.setFrameOrigin(panelOrigin)

        // Style the content view with rounded corners and background.
        // On macOS 26+ the SwiftUI content draws its own Liquid Glass, so the layer stays clear.
        if #available(macOS 26.0, *) {
            panel.contentView?.wantsLayer = true
            panel.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
            // Round the window as well as the glass: for a frame while the note grows, the
            // content is taller than the window, whose edge would cut it off square
            panel.contentView?.layer?.cornerRadius = AnnotationPopover.cornerRadius
            panel.contentView?.layer?.cornerCurve = .continuous
            panel.contentView?.layer?.masksToBounds = true
        } else if let contentView = panel.contentView {
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = 8
            contentView.layer?.masksToBounds = true
            contentView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            contentView.layer?.borderColor = NSColor.separatorColor.cgColor
            contentView.layer?.borderWidth = 0.5
        }

        // Start transparent and fade in. (No scale animation: it required moving the content
        // layer's anchor point, which left the content shifted and cropped once the window
        // resized to fit a reply.)
        panel.alphaValue = 0

        self.panel = panel

        // The content may have reported its final size while the panel was being built
        // (before it existed); apply it now, and again after the first layout pass.
        if let size = lastContentSize { resizePanel(toFit: size) }
        DispatchQueue.main.async { [weak self] in
            if let size = self?.lastContentSize { self?.resizePanel(toFit: size) }
        }

        if isUnfinished {
            // Out of sight until the person is back at the app, like any note that was set aside
            isSetAside = true
            panel.onFirstKey = { [weak self] in self?.focusTextField() }
            installClickOutsideMonitor()
            return
        }

        // Activate app and show the panel
        // Note: activateIgnoringOtherApps is a no-op on macOS 14+, so we use the
        // standard activate(). The polling loop handles the case where activation
        // is delayed or declined.
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)

        // Poll until the panel is ready for focus, then assign it.
        // On macOS 14+, programmatic activation is async and may take
        // multiple run loop cycles — especially on the first app switch.
        awaitActivationAndFocus()

        fadeIn(panel)
        startWatching()
    }

    private func fadeIn(_ panel: NSPanel) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }
    }

    /// Poll until the panel is key, then assign focus.
    /// On macOS 14+, NSPanel can become key without the app being fully "active"
    /// (NSApp.isActive), so we only gate on panel.isKeyWindow.
    private func awaitActivationAndFocus(attempt: Int = 0) {
        guard let panel = self.panel, !isSetAside else { return }

        // NSPanel can accept keyboard focus without full app activation —
        // only require the panel to be key, not NSApp.isActive
        if panel.isKeyWindow {
            focusTextField()
            return
        }

        // Give up after ~1s (20 attempts × 50ms) — reduced from 2s since we
        // no longer wait for NSApp.isActive
        guard attempt < 20 else {
            // Last resort: force focus anyway (better than no focus)
            focusTextField()
            return
        }

        // Re-poke activation each cycle — macOS may need repeated requests
        if !NSApp.isActive {
            NSApp.activate()
        }
        if !panel.isKeyWindow {
            panel.makeKeyAndOrderFront(nil)
        }

        // Poll again on next run loop cycle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.awaitActivationAndFocus(attempt: attempt + 1)
        }
    }

    /// Consolidate all focus logic: ensure panel is key, set first responder, notify SwiftUI
    private func focusTextField() {
        guard let panel = self.panel else { return }

        if !panel.isKeyWindow {
            panel.makeKeyAndOrderFront(nil)
        }

        // Walk the view hierarchy to find the actual NSTextField (or its field editor
        // NSTextView). makeFirstResponder on the hosting view container is not enough —
        // SwiftUI wraps the text field in multiple layers and the hosting view itself
        // is not the responder that accepts text input.
        // A saved note that isn't waiting on an answer opens for reading: no cursor.
        if !focusesOnOpen {
            panel.makeFirstResponder(nil)
        } else if let textField = textFieldToFocus {
            panel.makeFirstResponder(textField)
            // A text box selects everything in it when the cursor arrives, so the next key would
            // replace a note that was left half-written
            (textField.currentEditor() as? NSTextView)?.moveToEndOfDocument(nil)
        } else if let hostingView = panel.contentView?.subviews.first {
            // Fallback: target the hosting view if we can't find the text field
            panel.makeFirstResponder(hostingView)
        }

        // Post on next run-loop cycle so SwiftUI has one layout pass to settle
        // before @FocusState is assigned
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .loupePopoverReadyForFocus, object: nil)
        }
    }

    /// The text box the cursor goes into. There are two while the text of a saved note is being
    /// changed: that one, and the reply below it.
    private var textFieldToFocus: NSTextField? {
        guard let contentView = panel?.contentView else { return nil }
        let fromTheTop = Self.editableTextFields(in: contentView).sorted { first, second in
            first.convert(first.bounds, to: nil).maxY > second.convert(second.bounds, to: nil).maxY
        }
        return windowState?.text.field == .reply ? fromTheTop.last : fromTheTop.first
    }

    /// Every editable NSTextField in the view hierarchy
    private static func editableTextFields(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { subview -> [NSTextField] in
            if let textField = subview as? NSTextField, textField.isEditable { return [textField] }
            return editableTextFields(in: subview)
        }
    }

    /// Calculate where to position the panel origin based on the element frame and preferred edge
    private func calculatePanelOrigin(
        elementFrame: NSRect,
        contentSize: NSSize,
        preferredEdge: NSRectEdge
    ) -> NSPoint {
        var origin: NSPoint
        let edgeName: String

        // Position the popover adjacent to the element's edge, vertically/horizontally centered
        switch preferredEdge {
        case .minX:
            // Panel appears to the left of element
            origin = NSPoint(
                x: elementFrame.minX - contentSize.width - panelOffset,
                y: elementFrame.midY - contentSize.height / 2
            )
            edgeName = "minX (left of element)"
        case .maxX:
            // Panel appears to the right of element
            origin = NSPoint(
                x: elementFrame.maxX + panelOffset,
                y: elementFrame.midY - contentSize.height / 2
            )
            edgeName = "maxX (right of element)"
        case .minY:
            // Panel appears above element (in AppKit coords, minY is bottom, so "above" means higher Y)
            origin = NSPoint(
                x: elementFrame.midX - contentSize.width / 2,
                y: elementFrame.maxY + panelOffset
            )
            edgeName = "minY (above element)"
        case .maxY:
            // Panel appears below element
            origin = NSPoint(
                x: elementFrame.midX - contentSize.width / 2,
                y: elementFrame.minY - contentSize.height - panelOffset
            )
            edgeName = "maxY (below element)"
        @unknown default:
            origin = NSPoint(
                x: elementFrame.maxX + panelOffset,
                y: elementFrame.midY - contentSize.height / 2
            )
            edgeName = "unknown"
        }

        // Verbose positioning logs disabled
        // print("[Loupe] calculatePanelOrigin:")
        // print("[Loupe]   elementFrame = \(elementFrame)")
        // print("[Loupe]   contentSize = \(contentSize)")
        // print("[Loupe]   preferredEdge = \(edgeName)")
        // print("[Loupe]   calculated origin = \(origin)")

        // Ensure panel stays on screen (use the screen containing the element, not the focused screen)
        if let screen = NSScreen.screen(containing: elementFrame) ?? NSScreen.primaryScreen {
            let screenFrame = screen.visibleFrame

            // Clamp horizontal position
            if origin.x < screenFrame.minX {
                origin.x = screenFrame.minX
            } else if origin.x + contentSize.width > screenFrame.maxX {
                origin.x = screenFrame.maxX - contentSize.width
            }

            // Clamp vertical position
            if origin.y < screenFrame.minY {
                origin.y = screenFrame.minY
            } else if origin.y + contentSize.height > screenFrame.maxY {
                origin.y = screenFrame.maxY - contentSize.height
            }

            // print("[Loupe]   final origin (after clamping) = \(origin)")
        }

        return origin
    }

    /// Lay the note out and give the window its size right away. When that waits until the screen
    /// is drawn, the window follows a frame later, and for that frame it cuts the note off.
    private func fitWindow() {
        hostingController?.view.layoutSubtreeIfNeeded()
        if let lastContentSize { resizePanel(toFit: lastContentSize) }
    }

    /// Resize the panel when its content grows or shrinks (a reply is added, the reply box
    /// gets taller, details open, or the conversation has just been measured), keeping the
    /// panel on screen.
    private func resizePanel(toFit size: CGSize) {
        guard let panel, let windowState, let resize = resize(toFit: size) else { return }
        // A note that's getting shorter smoothly is still taller than that for a moment, and the
        // window would cut it off
        let timeLeft = windowState.resizeEnd.timeIntervalSinceNow + Self.settleTime
        if resize.frame.height < panel.frame.height, timeLeft > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + timeLeft) { [weak self] in
                guard let self, self.windowState === windowState, let latest = self.lastContentSize else { return }
                self.resizePanel(toFit: latest)
            }
            return
        }
        hold(toBottomEdge: resize.keepsBottomEdge)
        panel.setFrame(resize.frame, display: true)
        // The panel is transparent around the glass, so its shadow is traced from what's drawn.
        // Recompute it after resizing, or the old outline lingers behind the window, and again
        // once the content has finished animating to its new size.
        panel.invalidateShadow()
        DispatchQueue.main.asyncAfter(deadline: .now() + AnnotationPopover.resizeAnimationDuration + 0.05) { [weak panel] in
            panel?.invalidateShadow()
        }
    }

    /// How long after a smooth change of height ends it's safe to say that nothing moves anymore
    private static let settleTime: TimeInterval = 0.08

    /// Where the window goes when its content changes size, or nil if it's the right size already
    private func resize(toFit size: CGSize) -> (frame: NSRect, keepsBottomEdge: Bool)? {
        guard let panel, let windowState, size.width > 0, size.height > 0 else { return nil }
        let current = panel.frame
        let newSize = NSSize(width: ceil(size.width), height: ceil(size.height))
        guard abs(current.width - newSize.width) > 0.5 || abs(current.height - newSize.height) > 0.5 else { return nil }
        let screen = panel.screen ?? NSScreen.screen(containing: current) ?? NSScreen.primaryScreen
        return Self.resized(
            current, to: newSize, on: edge, keepsBottomEdge: windowState.keepsBottomEdge, in: screen?.visibleFrame ?? .infinite
        )
    }

    /// Hold the note to the edge of the window that stays put as it gets this size
    private func holdToStillEdge(toFit size: CGSize) {
        guard let resize = resize(toFit: size) else { return }
        hold(toBottomEdge: resize.keepsBottomEdge)
    }

    private func hold(toBottomEdge isBottom: Bool) {
        guard let windowState else { return }
        if windowState.keepsBottomEdge != isBottom {
            // The note may be on its way to a new height already, and this is part of that
            let isResizing = windowState.resizeEnd > Date()
            withAnimation(isResizing ? .smooth(duration: AnnotationPopover.resizeAnimationDuration) : nil) {
                windowState.keepsBottomEdge = isBottom
            }
        }
        (isBottom ? topPin : bottomPin)?.isActive = false
        (isBottom ? bottomPin : topPin)?.isActive = true
    }

    /// The window at its new size, and which of its edges stays put meanwhile.
    ///
    /// Above what the note is about it grows upward, and below it downward, or it would cover that
    /// and the note's number. Beside it, it grows downward, or upward when there isn't enough room
    /// below, and gets shorter the way it got taller. So opening and closing something leaves it
    /// where it was.
    /// - Parameters:
    ///   - keepsBottomEdge: Which edge stayed put the last time
    ///   - visible: The part of the screen it can be in
    nonisolated static func resized(
        _ frame: NSRect, to size: NSSize, on edge: NSRectEdge, keepsBottomEdge: Bool, in visible: NSRect
    ) -> (frame: NSRect, keepsBottomEdge: Bool) {
        let growth = size.height - frame.height
        let isUpward = switch edge {
        case .minY: true
        case .maxY: false
        default: growth > 0 ? frame.minY - growth < visible.minY : keepsBottomEdge
        }
        let new = moved(
            NSRect(x: frame.minX, y: isUpward ? frame.minY : frame.maxY - size.height, width: size.width, height: size.height),
            onto: visible
        )
        // Not always the edge it grew from: there may be no room left above either
        return (new, abs(new.minY - frame.minY) < abs(new.maxY - frame.maxY))
    }

    /// Put the open note beside what it's about again, now that it's somewhere else
    /// - Parameters: The same as for `showNewNote`
    func move(besideElementFrame elementFrame: NSRect, preferredEdge: NSRectEdge) {
        guard let panel else { return }
        stopWiggling()
        edge = preferredEdge
        hold(toBottomEdge: edge == .minY)
        // The window isn't the note's size while that's changing, so go by the size it will be
        let size = lastContentSize.map { NSSize(width: ceil($0.width), height: ceil($0.height)) } ?? panel.frame.size
        var origin = calculatePanelOrigin(elementFrame: elementFrame, contentSize: size, preferredEdge: preferredEdge)
        if edge != .minY { origin.y += size.height - panel.frame.height }
        panel.setFrameOrigin(origin)
    }

    /// Move a window just far enough that all of it shows. The top left wins if it doesn't fit.
    nonisolated static func moved(_ frame: NSRect, onto visible: NSRect) -> NSRect {
        var frame = frame
        if frame.minY < visible.minY { frame.origin.y = visible.minY }
        if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
        if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
        if frame.minX < visible.minX { frame.origin.x = visible.minX }
        return frame
    }

    // MARK: Using another app

    /// Make way for another app. A note with something unsaved in it goes out of sight until
    /// `bringBack()`. Any other closes, since there's nothing to lose.
    func setAside() {
        guard let panel, unsavedText != nil else {
            dismiss(animated: false)
            return
        }
        isSetAside = true
        // Escape isn't the note's until it's back. Clicks are still watched, since one in the
        // inspected app may be what brings it back.
        removeKeyboardMonitor()
        stopWiggling()
        keyboard?.stop()
        panel.orderOut(nil)
    }

    /// Show the note that was set aside again, where it was, with the cursor where the person
    /// left it. Call this once Loupe has heard about a click that brought them back.
    func bringBack() {
        guard isSetAside, let panel else { return }
        isSetAside = false
        // The display it was on may be gone
        if let screen = NSScreen.screen(containing: panel.frame) ?? NSScreen.primaryScreen {
            panel.setFrame(Self.moved(panel.frame, onto: screen.visibleFrame), display: false)
        }
        installKeyboardMonitor()
        panel.orderFrontRegardless()
        keyboard?.noteCameBack()
        // Not shown before when Loupe opened it again
        if panel.alphaValue < 1 { fadeIn(panel) }
    }

    /// The inspected app quit while the note is open, so whichever app macOS brought forward has
    /// the keyboard now. Loupe comes to the front instead, and typing goes on where it was.
    func keepWriting() {
        guard panel != nil, !isSetAside else { return }
        keyboard?.appDidQuit()
    }

    /// Loupe is still on its way to the front
    var isTakingAppsPlace: Bool { !isSetAside && keyboard?.isTakingAppsPlace ?? false }

    /// The inspected app was started again while the note is open. It takes the keyboard as it
    /// opens, but the person may be in the middle of a word.
    /// - Parameter cameForward: It came to the front just now
    func appDidReturn(as app: pid_t, cameForward: Bool = false) {
        inspectedApp = app
        keyboard?.appIsOpening(as: app, cameForward: cameForward)
    }

    // MARK: Clicks and keys

    /// Watch for clicks outside the note, and for Escape
    private func startWatching() {
        installClickOutsideMonitor()
        installKeyboardMonitor()
    }

    private func stopWatching() {
        removeClickOutsideMonitor()
        removeKeyboardMonitor()
        stopWiggling()
    }

    /// Install event monitor to show wiggle animation when clicking outside the panel (modal behavior)
    private func installClickOutsideMonitor() {
        // Use a GLOBAL monitor to detect clicks anywhere, including clicks that go to other apps.
        // This is necessary because the overlay window ignores mouse events when the popover is active,
        // allowing clicks to pass through to the target app. Global monitors observe but cannot consume events.
        let keyboard = NoteKeyboard(inspectedApp: inspectedApp, surroundings: ScreenSurroundings(note: panel))
        self.keyboard = keyboard
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: NoteKeyboard.mouseEvents) { [weak self] event in
            guard let self = self, let panel = self.panel else { return }

            if event.type == .leftMouseUp || event.type == .rightMouseUp {
                keyboard.mouseWentUp(event)
                return
            }
            guard !self.isSetAside else {
                keyboard.mouseWentDown(event)
                return
            }

            let clickLocation = NSEvent.mouseLocation
            let isInsidePanel = panel.frame.contains(clickLocation)

            // print("[Loupe] CLICK (global): location=\(clickLocation), panelFrame=\(panel.frame), isInsidePanel=\(isInsidePanel)")

            guard !isInsidePanel else { return }
            // Clicks that add to the note are the overlay's. One that came so soon after ⌘ that
            // the overlay couldn't take it still counts, rather than closing the note.
            if self.canPickMore, event.type == .leftMouseDown, OverlayWindowController.isAddKey(event.modifierFlags),
               self.takesMissedPick?(clickLocation) == true {
                self.keepKeyboard()
            } else {
                self.dismissUnlessTyping()
                // Still open, so keep typing in it
                if self.panel != nil { keyboard.mouseWentDown(event) }
            }
        }
    }

    /// Close the note window, unless that would lose something the user typed
    func dismissUnlessTyping() {
        // Reading a note (nothing typed yet): a click elsewhere just closes it,
        // like a standard macOS popover.
        guard unsavedText != nil else {
            dismiss()
            return
        }
        // Unsaved typing: wiggle instead of closing so nothing is lost
        wiggle()
    }

    /// Keep the keyboard in the note after a click that added to it but went to the app. The app
    /// only takes the keyboard once it has handled the click, so watch for that a moment.
    private func keepKeyboard() {
        guard let panel else { return }
        Task { [weak self, weak panel] in
            for _ in 0..<10 {
                guard let self, let panel, self.panel === panel, !self.isSetAside else { return }
                if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Remove the click-outside monitor
    private func removeClickOutsideMonitor() {
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        keyboard?.noteIsClosing()
        keyboard = nil
    }

    /// Install keyboard event monitor for Escape key
    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }

            // Check for Escape key (keyCode 53)
            if event.keyCode == 53 {
                self.dismiss()
                return nil  // Consume the event
            }

            return event
        }
    }

    /// Remove the keyboard monitor
    private func removeKeyboardMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    /// Animate a "wiggle" shake to indicate the popover is modal and cannot be dismissed by clicking outside
    private func wiggle() {
        guard let panel = panel else { return }

        // A second click can land mid-shake, so shake around where the window rests
        let restingX = restingX ?? panel.frame.origin.x
        self.restingX = restingX
        wiggleTask?.cancel()

        // Apply animation by adjusting the window frame directly with timed offsets
        let shakeOffsets: [CGFloat] = [-8, 8, -6, 6, -3, 3, 0]
        let interval: UInt64 = 57_000_000  // ~57ms per step (0.4s / 7 steps)

        wiggleTask = Task { @MainActor [weak self] in
            for offset in shakeOffsets {
                guard !Task.isCancelled, let self = self, let panel = self.panel else { return }
                // Only move sideways: typing can make the note taller while it shakes
                panel.setFrameOrigin(NSPoint(x: restingX + offset, y: panel.frame.origin.y))
                try? await Task.sleep(nanoseconds: interval)
            }
            if !Task.isCancelled { self?.restingX = nil }
        }
    }

    /// End a shake early, with the window back where it rests
    private func stopWiggling() {
        wiggleTask?.cancel()
        if let restingX, let panel {
            panel.setFrameOrigin(NSPoint(x: restingX, y: panel.frame.origin.y))
        }
        restingX = nil
    }

    /// Dismiss the current panel if shown
    /// - Parameter animated: Whether to animate the dismissal. Use `false` when replacing with a new popover.
    func dismiss(animated: Bool = true) {
        stopWatching()
        if let windowState {
            windowState.onSizeChange = nil
            windowState.onTextChange = nil
            self.windowState = nil
            onTextChange?()
        }
        shownNoteID = nil
        takesMoreElements = false
        isSetAside = false

        guard let panel = panel else {
            onDismissCallback?()
            onDismissCallback = nil
            return
        }

        // Clear reference immediately to prevent multiple popovers
        self.panel = nil

        if animated {
            // Fade out
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    panel.close()
                    self?.onDismissCallback?()
                    self?.onDismissCallback = nil
                }
            }
        } else {
            // Immediate dismissal (no animation)
            panel.close()
            onDismissCallback?()
            onDismissCallback = nil
        }
    }
}
