@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - Picked Element

/// An element picked for a new note, by clicking it or catching it in a box
struct PickedElement: Identifiable, Sendable {
    /// The element itself, as long as its app keeps running. After that it can only be found again
    /// by what the note keeps about it.
    fileprivate(set) var element: UncheckedElement?
    /// What the note keeps about it. A box only knows its name and place at first; the rest is
    /// read while the person writes.
    fileprivate(set) var details: NoteElement
    /// The part that's showing, leaving out what's scrolled away (AX coordinates)
    fileprivate(set) var visibleFrame: CGRect
    /// Everything the hover read about it, when it was picked by clicking
    let info: AXElementInfo?
    /// Loupe looked for it again and couldn't find it
    fileprivate(set) var isMissing = false

    var id: UUID { details.id }
    var isRow: Bool { details.role == kAXRowRole }

    /// The element under the pointer
    init(_ info: AXElementInfo) {
        element = UncheckedElement(element: info.element)
        details = NoteElement(info)
        visibleFrame = info.frame
        self.info = info
    }

    /// Something caught in a box
    /// - Parameter windowFrame: The app's window, so the note can follow it even if nothing more
    ///   can be read about the element
    init(_ item: WindowContents.Item, windowFrame: CGRect?) {
        element = item.element
        details = NoteElement(
            role: item.role,
            subrole: item.subrole,
            identifier: item.identifier,
            title: item.title,
            description: item.description,
            value: item.value,
            textInside: item.textInside.isEmpty ? nil : item.textInside,
            frame: item.frame,
            windowFrame: windowFrame
        )
        visibleFrame = item.visibleFrame
        info = nil
    }

    /// An element of a note that was left half-written
    fileprivate init(_ details: NoteElement) {
        self.details = details
        visibleFrame = details.frame
        info = nil
    }

    /// Whether both are the same element in the app
    fileprivate func isSame(as other: PickedElement) -> Bool {
        if let element, let otherElement = other.element { return element.isSame(as: otherElement) }
        // One of them had to be found again, so go by where they are
        return !isMissing && !other.isMissing && details.role == other.details.role
            && visibleFrame.insetBy(dx: -1, dy: -1).contains(other.visibleFrame)
            && other.visibleFrame.insetBy(dx: -1, dy: -1).contains(visibleFrame)
    }

    /// Whether this is a list row with the other element inside it
    fileprivate func isRow(around other: PickedElement) -> Bool {
        isRow && !isMissing && !other.isMissing && !isSame(as: other)
            && visibleFrame.insetBy(dx: -1, dy: -1).contains(other.visibleFrame)
    }
}

// MARK: - Note Selection

/// The elements a new note will be about, from the first pick until the note is added.
/// Each new note gets its own, so one that's still being read when it's added can finish.
@MainActor
final class NoteSelection {
    typealias Reader = @MainActor ([PickedElement]) async -> AccessibilityInspector.NoteDetails

    /// In reading order
    private(set) var elements: [PickedElement] = []
    /// The title of the window they're in
    private(set) var windowTitle: String?

    private let read: Reader
    private var reads: [Task<Void, Never>] = []

    /// - Parameters:
    ///   - draft: The half-written note to go on with, if there is one
    ///   - read: Reads everything the note keeps about elements that were just picked
    init(draft: NoteDraft? = nil, read: @escaping Reader) {
        self.read = read
        elements = draft?.elements.map(PickedElement.init) ?? []
        windowTitle = draft?.windowTitle
    }

    var isEmpty: Bool { elements.isEmpty }

    /// Around everything picked, as far as Loupe can find it, or else where it was last seen
    /// (AX coordinates)
    var area: CGRect { area(leavingOut: []) }

    /// - Parameter lost: What hasn't turned up yet since the app was started again
    func area(leavingOut lost: Set<UUID>) -> CGRect {
        located(leavingOut: lost).map(\.visibleFrame).reduce(.null) { $0.union($1) }
    }

    /// The elements Loupe can find, or all of them, where they were last seen, when it can't find any
    func located(leavingOut lost: Set<UUID>) -> [PickedElement] {
        let found = elements.filter { !$0.isMissing && !lost.contains($0.id) }
        return found.isEmpty ? elements : found
    }

    /// The picked element at a point (AX coordinates): the smallest, where one is inside another
    func element(at point: CGPoint) -> PickedElement? {
        elements
            .filter { !$0.isMissing && $0.visibleFrame.contains(point) }
            .min { $0.visibleFrame.width * $0.visibleFrame.height < $1.visibleFrame.width * $1.visibleFrame.height }
    }

    /// Pick more elements, and start reading everything the note keeps about them
    /// - Parameter details: What the note keeps, when that has already been read
    func add(_ picked: [PickedElement], details: AccessibilityInspector.NoteDetails? = nil) {
        elements = Self.adding(picked, to: elements)
        if windowTitle == nil { windowTitle = picked.first?.info?.windowTitle }
        if let details {
            keep(details)
            return
        }
        let new = picked.filter { candidate in elements.contains { $0.id == candidate.id } }
        guard !new.isEmpty else { return }
        reads.append(Task { await readAll(new) })
    }

    /// How long to keep going back to an app that stops answering, before the note makes do with
    /// what's known. An app is often busy for a moment, but one that hangs shouldn't hold a note up.
    nonisolated static let retryLimit: Duration = .seconds(4)
    nonisolated static let retryPause: Duration = .milliseconds(300)

    private func readAll(_ picked: [PickedElement]) async {
        let giveUp = ContinuousClock.now + Self.retryLimit
        var missing = picked
        while true {
            let details = await read(missing)
            keep(details)
            missing.removeAll { details.elements[$0.id] != nil }
            guard details.isCutShort, !missing.isEmpty, ContinuousClock.now < giveUp else { return }
            try? await Task.sleep(for: Self.retryPause)
        }
    }

    func remove(_ id: UUID) {
        elements.removeAll { $0.id == id }
    }

    /// The app's window moved, and everything in it moved along
    func windowDidMove(from old: CGRect, to new: CGRect) {
        for index in elements.indices {
            elements[index].visibleFrame = elements[index].visibleFrame.offsetBy(dx: new.minX - old.minX, dy: new.minY - old.minY)
        }
    }

    // MARK: After the app was restarted

    /// The app that everything was picked in isn't running anymore
    func appDidQuit() {
        for index in elements.indices { elements[index].element = nil }
    }

    /// The elements that have to be found again by what the note keeps about them
    var elementsToFind: [NoteElement] { elements.filter { $0.element == nil }.map(\.details) }

    /// Loupe looked for one of them
    /// - Parameter location: Where it is now, or was last seen
    func didLook(for id: UUID, _ location: NoteElementLocation, currentWindowFrame: CGRect?) {
        guard let index = elements.firstIndex(where: { $0.id == id }) else { return }
        elements[index].visibleFrame = location.frame(currentWindowFrame: currentWindowFrame)
        elements[index].isMissing = location.isMissing
        guard !location.isMissing else { return }
        // The note goes by where it is now, not where it was before the app was restarted
        elements[index].details.frame = location.frame
        if let origin = location.windowOrigin { elements[index].details.windowFrame?.origin = origin }
    }

    /// Everything the note keeps about its elements, once it has all been read
    func finished() async -> [NoteElement] {
        for read in reads { await read.value }
        return elements.map(\.details)
    }

    private func keep(_ details: AccessibilityInspector.NoteDetails) {
        for index in elements.indices {
            if let read = details.elements[elements[index].id] { elements[index].details = read }
        }
        if let title = details.windowTitle { windowTitle = title }
    }

    /// What's picked after adding more. The box shows this while it's dragged, so what lights up
    /// is what ends up on the note.
    ///
    /// Nothing is picked twice: a list row stands for everything in it, so picks inside a row
    /// give way to the row.
    static func adding(_ new: [PickedElement], to picked: [PickedElement]) -> [PickedElement] {
        let added = new.filter { candidate in
            !picked.contains { $0.isSame(as: candidate) || $0.isRow(around: candidate) }
        }
        let kept = picked.filter { existing in !added.contains { $0.isRow(around: existing) } }
        return ReadingOrder.sorted(kept + added, by: \.visibleFrame)
    }
}
