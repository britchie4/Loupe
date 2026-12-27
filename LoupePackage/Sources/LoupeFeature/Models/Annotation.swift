import Foundation
import CoreGraphics
import Combine

// MARK: - Note Status

/// Where a note stands in the hand-off to a coding agent
public enum NoteStatus: String, Codable, CaseIterable, Sendable {
    /// Written, not yet picked up by an agent
    case pending
    /// An agent has read the note
    case seen
    /// An agent reports the change is made
    case done
    /// An agent (or the user) decided not to act on the note
    case dismissed

    public var displayName: String {
        switch self {
        case .pending: return "Open"
        case .seen: return "Seen by agent"
        case .done: return "Done"
        case .dismissed: return "Dismissed"
        }
    }

    /// Whether the note still needs work
    public var isOpen: Bool {
        self == .pending || self == .seen
    }
}

// MARK: - Note Reply

/// A message attached to a note, for example an agent explaining what it changed
public struct NoteReply: Identifiable, Equatable, Codable, Sendable {
    public enum Author: String, Codable, Sendable {
        case agent
        case user
    }

    public let id: UUID
    public let author: Author
    public let text: String
    public let createdAt: Date

    public init(id: UUID = UUID(), author: Author, text: String, createdAt: Date = Date()) {
        self.id = id
        self.author = author
        self.text = text
        self.createdAt = createdAt
    }
}

// MARK: - Annotation

/// Represents an annotation attached to an accessibility element
public struct Annotation: Identifiable, Equatable, Codable {
    public let id: UUID
    public let badgeNumber: Int
    public var text: String
    public let elementFrame: CGRect
    public let elementRole: String
    public let elementSubrole: String?
    public let elementIdentifier: String?
    public let elementTitle: String?
    /// The accessibility description, which names SwiftUI controls that have no title.
    /// Missing from notes saved before Loupe 2.0.
    public let elementDescription: String?
    public let elementValue: String?
    /// The words inside a list row or cell, which rarely has a name of its own
    public let elementTextInside: [String]?
    public let hierarchyPath: [HierarchyNode]
    public let windowTitle: String?
    /// Frame of the containing window when the note was made, so badges can follow the window
    public let windowFrame: CGRect?
    public let appName: String
    public let bundleIdentifier: String?
    public let createdAt: Date

    // Hand-off state
    public var status: NoteStatus
    public var replies: [NoteReply]
    public var updatedAt: Date

    // Extended properties for detailed/forensic output
    public let siblings: [SiblingInfo]
    public let windowLevel: Int?
    public let allAttributes: [String: String]?

    /// The rest of the elements, when the note was made on several at once. Missing from notes
    /// on one element, including every note saved before groups existed.
    public let otherElements: [NoteElement]?

    /// Sibling context as a formatted string (backward-compatible computed property)
    public var siblingContext: String? { mainElement.siblingContext }

    public init(
        id: UUID = UUID(),
        badgeNumber: Int,
        text: String,
        elementFrame: CGRect,
        elementRole: String,
        elementSubrole: String? = nil,
        elementIdentifier: String?,
        elementTitle: String? = nil,
        elementDescription: String? = nil,
        elementValue: String? = nil,
        elementTextInside: [String]? = nil,
        hierarchyPath: [HierarchyNode] = [],
        windowTitle: String? = nil,
        windowFrame: CGRect? = nil,
        appName: String = "",
        bundleIdentifier: String? = nil,
        createdAt: Date = Date(),
        status: NoteStatus = .pending,
        replies: [NoteReply] = [],
        siblings: [SiblingInfo] = [],
        windowLevel: Int? = nil,
        allAttributes: [String: String]? = nil,
        otherElements: [NoteElement]? = nil
    ) {
        self.id = id
        self.badgeNumber = badgeNumber
        self.text = text
        self.elementFrame = elementFrame
        self.elementRole = elementRole
        self.elementSubrole = elementSubrole
        self.elementIdentifier = elementIdentifier
        self.elementTitle = elementTitle
        self.elementDescription = elementDescription
        self.elementValue = elementValue
        self.elementTextInside = elementTextInside
        self.hierarchyPath = hierarchyPath
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.createdAt = createdAt
        self.status = status
        self.replies = replies
        self.updatedAt = createdAt
        self.siblings = siblings
        self.windowLevel = windowLevel
        self.allAttributes = allAttributes
        self.otherElements = otherElements
    }

    // MARK: Elements

    /// The element kept in the note's own fields: the only one, or the first of a group
    public var mainElement: NoteElement {
        NoteElement(
            id: id,
            role: elementRole,
            subrole: elementSubrole,
            identifier: elementIdentifier,
            title: elementTitle,
            description: elementDescription,
            value: elementValue,
            textInside: elementTextInside,
            frame: elementFrame,
            windowFrame: windowFrame,
            hierarchyPath: hierarchyPath,
            siblings: siblings,
            allAttributes: allAttributes
        )
    }

    /// Every element the note is about, in reading order
    public var elements: [NoteElement] { [mainElement] + (otherElements ?? []) }

    /// The note is about several elements at once
    public var isGroup: Bool { !(otherElements ?? []).isEmpty }

    /// The key notes are grouped under: the app's bundle ID, or its name when there is none
    public var appKey: String {
        AnnotationStore.appKey(bundleIdentifier: bundleIdentifier, appName: appName)
    }

    /// AI-friendly location string for identifying this element
    public var aiLocationString: String {
        hierarchyPath.aiLocationString
    }

    /// Display label formatted according to the naming style: the element's name, or for a
    /// group how many there are ("3 buttons")
    /// - Parameter style: The naming style to use
    public func displayLabel(style: NamingStyle) -> String {
        elements.displayLabel(style: style)
    }

    /// Search patterns that AI agents can use to find this element in code
    public var searchPatterns: [String] { mainElement.searchPatterns }

    /// Display label for the element (defaults to humanized)
    public var displayLabel: String {
        displayLabel(style: .humanized)
    }

    /// The element's frame adjusted for how far its window has moved since the note was made
    /// - Parameter currentWindowFrame: The window's frame now, in the same (AX) coordinates
    public func elementFrame(currentWindowFrame: CGRect?) -> CGRect {
        guard let original = windowFrame, let current = currentWindowFrame else { return elementFrame }
        return elementFrame.offsetBy(
            dx: current.origin.x - original.origin.x,
            dy: current.origin.y - original.origin.y
        )
    }

    /// Position for the badge (top-right corner of the element)
    public var badgePosition: CGPoint {
        CGPoint(
            x: elementFrame.maxX - 8,
            y: elementFrame.minY + 8
        )
    }
}

// MARK: - Annotation Store

/// Manages notes, grouped per app and saved to disk so they survive quitting Loupe.
///
/// `annotations` always holds the notes for the currently selected app.
@MainActor
public final class AnnotationStore: ObservableObject {
    /// Notes for the currently selected app
    @Published public private(set) var annotations: [Annotation] = []

    /// The app whose notes are in `annotations`
    public private(set) var currentAppKey: String?

    /// How many notes, across every app, end with a question from an agent
    /// that the person hasn't answered yet. Drives the menu bar's coral dot.
    @Published public private(set) var questionsForYou = 0

    /// Sends a note each time an agent's new message on it asks the person a question,
    /// so Loupe can tell them without their having to watch the badges
    public let agentAskedQuestion = PassthroughSubject<Annotation, Never>()

    /// How many of the current app's notes were just cleared and can be brought back
    @Published public private(set) var undoableClearCount = 0

    /// Every app's notes, keyed by `appKey`
    private var notesByApp: [String: [Annotation]] = [:]

    /// Notes each app had when they were cleared, until a new note is added or Loupe quits
    private var clearedNotes: [String: [Annotation]] = [:]

    /// Where notes are saved; nil keeps them in memory only
    private let fileURL: URL?

    /// Default location: Application Support/<bundle id>/Notes.json
    public static var defaultFileURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let folder = Bundle.main.bundleIdentifier ?? "Loupe"
        return support.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("Notes.json")
    }

    /// The key notes are grouped under for an app
    public nonisolated static func appKey(bundleIdentifier: String?, appName: String) -> String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty { return bundleIdentifier }
        return appName
    }

    /// - Parameter fileURL: Where to save notes. Pass nil to keep notes in memory only.
    public init(fileURL: URL? = AnnotationStore.defaultFileURL) {
        self.fileURL = fileURL
        load()
        recountQuestions()
    }

    // MARK: - App Selection

    /// Switch to another app's notes
    public func selectApp(key: String?) {
        currentAppKey = key
        refreshCurrent()
    }

    /// Notes for any app (used by the agent connection)
    public func notes(forAppKey key: String) -> [Annotation] {
        notesByApp[key] ?? []
    }

    /// Keys of every app that has notes
    public var appKeys: [String] {
        notesByApp.keys.filter { !(notesByApp[$0]?.isEmpty ?? true) }.sorted()
    }

    /// Every element with a note, in any app
    var elementIDs: Set<UUID> {
        Set(notesByApp.values.joined().flatMap { [$0.id] + ($0.otherElements ?? []).map(\.id) })
    }

    /// Find a note in any app
    public func note(id: UUID) -> Annotation? {
        for notes in notesByApp.values {
            if let note = notes.first(where: { $0.id == id }) { return note }
        }
        return nil
    }

    // MARK: - Editing

    /// Add a new note on one element
    public func addAnnotation(
        text: String,
        for element: AXElementInfo,
        windowTitle: String? = nil,
        allAttributes: [String: String]? = nil,
        appName: String = "",
        bundleIdentifier: String? = nil
    ) -> Annotation {
        addNote(
            text,
            on: NoteElement(element, allAttributes: allAttributes),
            windowTitle: windowTitle,
            windowLevel: element.windowLevel,
            appName: appName,
            bundleIdentifier: bundleIdentifier
        )
    }

    /// Add a new note on an element, or on several at once
    /// - Parameters:
    ///   - element: The element, or the first of a group. The note takes its id.
    ///   - others: The rest of the group, in reading order
    @discardableResult
    public func addNote(
        _ text: String,
        on element: NoteElement,
        and others: [NoteElement] = [],
        windowTitle: String? = nil,
        windowLevel: Int? = nil,
        appName: String = "",
        bundleIdentifier: String? = nil
    ) -> Annotation {
        let key = Self.appKey(bundleIdentifier: bundleIdentifier, appName: appName)
        let existing = notesByApp[key] ?? []
        let annotation = Annotation(
            id: element.id,
            badgeNumber: (existing.map(\.badgeNumber).max() ?? 0) + 1,
            text: text,
            elementFrame: element.frame,
            elementRole: element.role,
            elementSubrole: element.subrole,
            elementIdentifier: element.identifier,
            elementTitle: element.title,
            elementDescription: element.description,
            elementValue: element.value,
            elementTextInside: element.textInside,
            hierarchyPath: element.hierarchyPath,
            windowTitle: windowTitle,
            windowFrame: element.windowFrame,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            siblings: element.siblings,
            windowLevel: windowLevel,
            allAttributes: element.allAttributes,
            otherElements: others.isEmpty ? nil : others
        )
        notesByApp[key, default: []].append(annotation)
        // The person has started over, and the new note took a cleared note's number
        clearedNotes[key] = nil
        didChange()
        return annotation
    }

    /// Remove an annotation by ID
    public func removeAnnotation(id: UUID) {
        for key in notesByApp.keys {
            notesByApp[key]?.removeAll { $0.id == id }
        }
        didChange()
    }

    /// Update annotation text
    public func updateAnnotation(id: UUID, text: String) {
        modify(id: id) { $0.text = text }
    }

    /// Change a note's status, optionally adding a reply that explains why
    @discardableResult
    public func setStatus(id: UUID, to status: NoteStatus, message: String? = nil, author: NoteReply.Author = .agent) -> Annotation? {
        let hasMessage = !(message ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let updated = modify(id: id) { note in
            note.status = status
            if let message, hasMessage {
                note.replies.append(NoteReply(author: author, text: message))
            }
        }
        if hasMessage, author == .agent { announceIfQuestion(updated) }
        return updated
    }

    /// Add the user's own reply from the note window. Replying puts the note back to open
    /// (pending) so an agent's next look at the open notes picks it up again.
    @discardableResult
    public func addUserReply(id: UUID, text: String) -> Annotation? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return note(id: id) }
        return modify(id: id) { note in
            note.replies.append(NoteReply(author: .user, text: trimmed))
            note.status = .pending
        }
    }

    /// Add a reply to a note
    @discardableResult
    public func addReply(id: UUID, text: String, author: NoteReply.Author) -> Annotation? {
        let updated = modify(id: id) { $0.replies.append(NoteReply(author: author, text: text)) }
        if author == .agent { announceIfQuestion(updated) }
        return updated
    }

    /// Tell listeners when an agent's newest message leaves the note asking the person something
    private func announceIfQuestion(_ note: Annotation?) {
        guard let note, NoteAttention(note: note) == .questionForYou else { return }
        agentAskedQuestion.send(note)
    }

    /// Find annotation near a given point (for click detection)
    public func annotation(near point: CGPoint, tolerance: CGFloat = 20) -> Annotation? {
        annotations.first { annotation in
            let badgePos = annotation.badgePosition
            let distance = hypot(point.x - badgePos.x, point.y - badgePos.y)
            return distance <= tolerance
        }
    }

    /// Clear the current app's notes. `undoClear` brings them back.
    public func clear() {
        guard let key = currentAppKey, let notes = notesByApp[key], !notes.isEmpty else { return }
        clearedNotes[key] = notes
        notesByApp[key] = nil
        didChange()
    }

    /// Bring back the current app's notes as they were when they were cleared, replies and all
    public func undoClear() {
        guard let key = currentAppKey, let notes = clearedNotes.removeValue(forKey: key) else { return }
        notesByApp[key] = notes + (notesByApp[key] ?? [])
        didChange()
    }

    // MARK: - Private

    @discardableResult
    private func modify(id: UUID, _ change: (inout Annotation) -> Void) -> Annotation? {
        for key in notesByApp.keys {
            if let index = notesByApp[key]?.firstIndex(where: { $0.id == id }) {
                change(&notesByApp[key]![index])
                notesByApp[key]![index].updatedAt = Date()
                let updated = notesByApp[key]![index]
                didChange()
                return updated
            }
        }
        return nil
    }

    private func didChange() {
        notesByApp = notesByApp.filter { !$0.value.isEmpty }
        refreshCurrent()
        recountQuestions()
        save()
    }

    private func recountQuestions() {
        let count = notesByApp.values.joined().filter { NoteAttention(note: $0) == .questionForYou }.count
        if count != questionsForYou { questionsForYou = count }
    }

    private func refreshCurrent() {
        annotations = currentAppKey.flatMap { notesByApp[$0] } ?? []
        let cleared = currentAppKey.flatMap { clearedNotes[$0]?.count } ?? 0
        if cleared != undoableClearCount { undoableClearCount = cleared }
    }

    // MARK: - Persistence

    /// On-disk format, versioned so it can change later
    private struct SavedNotes: Codable {
        var version: Int
        var apps: [String: [Annotation]]
    }

    private func load() {
        guard let fileURL, let saved = JSONFile.read(SavedNotes.self, from: fileURL) else { return }
        notesByApp = saved.apps
    }

    private func save() {
        guard let fileURL else { return }
        JSONFile.write(SavedNotes(version: 1, apps: notesByApp), to: fileURL)
    }
}

// MARK: - JSON Coding

/// Loupe's own files in Application Support
enum JSONFile {
    /// - Returns: nil when there's no file yet, or it can't be read. One that can't be read is
    ///   moved aside, so the next save doesn't overwrite it.
    static func read<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder.loupe.decode(type, from: data)
        } catch {
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            print("[Loupe] Could not read \(url.lastPathComponent), moved aside: \(error)")
            return nil
        }
    }

    static func write(_ value: some Encodable, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder.loupe.encode(value).write(to: url, options: .atomic)
        } catch {
            print("[Loupe] Could not save \(url.lastPathComponent): \(error)")
        }
    }
}

extension JSONEncoder {
    static var loupe: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var loupe: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
