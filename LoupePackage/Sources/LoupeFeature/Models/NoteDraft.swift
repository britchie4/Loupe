import Foundation

// MARK: - Note Text

/// What's typed in a note window and not saved yet
struct NoteText: Codable, Equatable, Sendable {
    /// The window's text boxes
    enum Field: String, Codable, Sendable {
        case newNote, reply, edit
    }

    var newNote = ""
    var reply = ""
    /// The note's own text while the person changes it, nil the rest of the time
    var edit: String?
    /// The box the cursor was last in
    var field: Field?

    /// Whether closing the window would lose something
    /// - Parameter saved: The note's text as it's saved, or nil for a new note
    func isUnsaved(comparedTo saved: String?) -> Bool {
        !newNote.isBlank || !reply.isBlank || (edit != nil && edit != saved)
    }
}

extension String {
    /// Nothing in it but spaces and line breaks
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

// MARK: - Note Draft

/// A note, reply or edit that was started and not added yet, with what it's about
struct NoteDraft: Codable, Equatable, Sendable {
    var text: NoteText
    /// The saved note it's a reply to or a change of, or nil for a new note
    var noteID: UUID?
    /// What a new note is about
    var elements: [NoteElement] = []
    var windowTitle: String?
    /// Elements can be added to a new note by ⌘-clicking them
    var canPickMore = true
}

// MARK: - Note Draft Store

/// Keeps each app's half-written note, so it's there when the person comes back to that app, also
/// after Loupe quits or crashes. Kept apart from the `AnnotationStore`, since agents read that one
/// and shouldn't see a note before it's added.
@MainActor
final class NoteDraftStore {
    /// The half-written note for each app, by its key in the `AnnotationStore`
    private var drafts: [String: NoteDraft]
    /// Where they're saved; nil keeps them in memory only
    private let fileURL: URL?
    private var pendingSave: Task<Void, Never>?

    /// How far behind the typing the saved copy can be
    static let saveInterval: Duration = .seconds(1)

    /// Default location: Drafts.json, beside the notes
    static var defaultFileURL: URL? {
        AnnotationStore.defaultFileURL?.deletingLastPathComponent().appendingPathComponent("Drafts.json")
    }

    /// - Parameter fileURL: Where to save them. Pass nil to keep them in memory only.
    init(fileURL: URL?) {
        self.fileURL = fileURL
        drafts = fileURL.flatMap { JSONFile.read(SavedDrafts.self, from: $0) }?.apps ?? [:]
    }

    func draft(for appKey: String) -> NoteDraft? { drafts[appKey] }

    /// Keep an app's half-written note as it is now
    /// - Parameter draft: nil once it has been added or cancelled, which removes it right away
    func keep(_ draft: NoteDraft?, for appKey: String) {
        guard drafts[appKey] != draft else { return }
        drafts[appKey] = draft
        if draft == nil {
            save()
        } else if pendingSave == nil {
            // Not on every key press, but soon enough that a crash costs no more than a word
            pendingSave = Task { [weak self] in
                try? await Task.sleep(for: Self.saveInterval)
                if !Task.isCancelled { self?.save() }
            }
        }
    }

    /// Save what's still waiting to be, for when Loupe is about to quit
    func saveNow() {
        if pendingSave != nil { save() }
    }

    // MARK: Persistence

    /// On-disk format, versioned so it can change later
    private struct SavedDrafts: Codable {
        var version: Int
        var apps: [String: NoteDraft]
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let fileURL else { return }
        if drafts.isEmpty {
            // Nothing is left behind of a note that was added or cancelled
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            JSONFile.write(SavedDrafts(version: 1, apps: drafts), to: fileURL)
        }
    }
}
