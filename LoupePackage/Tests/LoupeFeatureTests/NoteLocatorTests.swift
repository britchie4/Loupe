import Testing
import Foundation
import ApplicationServices
@testable import LoupeFeature

/// Recognising a note's element again after the app changes
struct ElementFingerprintTests {

    private let save = ElementFingerprint(
        role: "AXButton", identifier: "saveButton", title: "Save",
        pathRoles: ["AXApplication", "AXWindow", "AXGroup", "AXButton"]
    )

    @Test func sameElementMatchesConfidently() throws {
        let score = try #require(save.matchScore(save))
        #expect(score >= ElementFingerprint.confidentScore)
    }

    @Test func movedIntoANewContainerStillMatchesByIdentifierAndName() throws {
        let moved = ElementFingerprint(
            role: "AXButton", identifier: "saveButton", title: "Save",
            pathRoles: ["AXApplication", "AXWindow", "AXGroup", "AXGroup", "AXButton"]
        )
        let score = try #require(save.matchScore(moved))
        #expect(score >= ElementFingerprint.confidentScore)
    }

    @Test func differentRoleOrIdentifierIsNeverAMatch() {
        #expect(save.matchScore(ElementFingerprint(role: "AXStaticText", identifier: "saveButton", title: "Save")) == nil)
        #expect(save.matchScore(ElementFingerprint(role: "AXButton", identifier: "cancelButton", title: "Save")) == nil)
    }

    @Test func renamedWithoutIdentifierIsNotConfident() throws {
        let note = ElementFingerprint(role: "AXButton", title: "Save")
        let renamed = ElementFingerprint(role: "AXButton", title: "Save draft")
        let score = try #require(note.matchScore(renamed))
        #expect(score < ElementFingerprint.confidentScore)
    }

    @Test func swiftUIButtonsMatchByDescription() throws {
        // SwiftUI reports a button's words as its description, not its title
        let note = ElementFingerprint(role: "AXButton", description: "Export")
        let score = try #require(note.matchScore(ElementFingerprint(role: "AXButton", description: "Export")))
        #expect(score >= ElementFingerprint.confidentScore)
    }

    @Test func textLabelsMatchByTheirWords() throws {
        let note = ElementFingerprint(role: "AXStaticText", value: "No results")
        let score = try #require(note.matchScore(ElementFingerprint(role: "AXStaticText", value: " No results ")))
        #expect(score >= ElementFingerprint.confidentScore)
    }

    @Test func generatedIdentifiersAreIgnored() {
        let note = ElementFingerprint(role: "AXGroup", identifier: "_NS:31")
        #expect(note.identifier == nil)
        #expect(note.hasIdentity == false)
        // A different generated identifier doesn't rule a candidate out
        #expect(note.matchScore(ElementFingerprint(role: "AXGroup", identifier: "_NS:44")) != nil)
    }

    @Test func shortPathsMatchTheEndOfLongerOnes() {
        #expect(ElementFingerprint.pathsMatch(["AXGroup", "AXButton"], ["AXApplication", "AXWindow", "AXGroup", "AXButton"]))
        #expect(!ElementFingerprint.pathsMatch(["AXToolbar", "AXButton"], ["AXApplication", "AXWindow", "AXGroup", "AXButton"]))
        #expect(!ElementFingerprint.pathsMatch([], ["AXButton"]))
    }
}

/// Where badges go as elements move, go missing and come back
@MainActor
struct NoteLocatorTests {

    private let store = AnnotationStore(fileURL: nil)
    private let locator: NoteLocator
    private let window = CGRect(x: 100, y: 100, width: 800, height: 600)

    init() {
        locator = NoteLocator(store: store)
        store.selectApp(key: "com.example.app")
    }

    private func addNote(title: String = "Save", role: String = "AXButton", path: [HierarchyNode]? = nil, app: String = "com.example.app") -> Annotation {
        store.addAnnotation(
            text: "Make it blue",
            for: AXElementInfo(
                role: role,
                identifier: nil,
                title: title,
                value: nil,
                frame: CGRect(x: 120, y: 140, width: 60, height: 24),
                hierarchyPath: path ?? [HierarchyNode(role: "AXWindow", title: "Main"), HierarchyNode(role: role, title: title)],
                element: AXUIElementCreateSystemWide(),
                windowFrame: window
            ),
            appName: "Example",
            bundleIdentifier: app
        )
    }

    @Test func badgeStartsWhereTheNoteWasMade() {
        let note = addNote()
        #expect(locator.frame(for: note, currentWindowFrame: window) == note.elementFrame)
        #expect(!locator.isMissing(note.id))
    }

    @Test func badgeFollowsAnElementThatMoved() {
        let note = addNote()
        let moved = CGRect(x: 400, y: 300, width: 60, height: 24)
        locator.apply(ElementSearchResult(windowOrigin: window.origin, found: [note.id: moved]), missingAfter: 2)

        #expect(locator.frame(for: note, currentWindowFrame: window) == moved)
        // And still follows the window when it's dragged before the next check
        let dragged = window.offsetBy(dx: 50, dy: -20)
        #expect(locator.frame(for: note, currentWindowFrame: dragged) == moved.offsetBy(dx: 50, dy: -20))
    }

    @Test func elementIsMissingOnlyAfterSearchesInARowComeUpEmpty() {
        let note = addNote()
        let moved = CGRect(x: 400, y: 300, width: 60, height: 24)
        locator.apply(ElementSearchResult(windowOrigin: window.origin, found: [note.id: moved]), missingAfter: 2)

        let empty = ElementSearchResult(windowOrigin: window.origin, notFound: [note.id], searchedWindows: true)
        locator.apply(empty, missingAfter: 2)
        #expect(!locator.isMissing(note.id))

        locator.apply(empty, missingAfter: 2)
        #expect(locator.isMissing(note.id))
        // The faded badge stays where the element was last seen
        #expect(locator.frame(for: note, currentWindowFrame: window) == moved)

        // When the element turns up again, the badge is back to normal
        locator.apply(ElementSearchResult(windowOrigin: window.origin, found: [note.id: moved]), missingAfter: 2)
        #expect(!locator.isMissing(note.id))
    }

    @Test func neverFoundElementIsMissingAtItsOriginalSpot() {
        let note = addNote()
        locator.apply(ElementSearchResult(windowOrigin: window.origin, notFound: [note.id]), missingAfter: 1)
        #expect(locator.isMissing(note.id))
        #expect(locator.frame(for: note, currentWindowFrame: window) == note.elementFrame)
    }

    @Test func resultsForOtherAppsNotesAreIgnored() {
        let other = addNote(app: "com.example.other")
        locator.apply(ElementSearchResult(windowOrigin: window.origin, notFound: [other.id]), missingAfter: 1)
        #expect(!locator.isMissing(other.id))
        #expect(locator.locations[other.id] == nil)
    }

    @Test func menuNotesStayWhereTheyWereMade() {
        let menuItem = addNote(title: "Paste", role: "AXMenuItem", path: [
            HierarchyNode(role: "AXApplication", title: "Example"),
            HierarchyNode(role: "AXMenuBar"),
            HierarchyNode(role: "AXMenuBarItem", title: "Edit"),
            HierarchyNode(role: "AXMenu"),
            HierarchyNode(role: "AXMenuItem", title: "Paste"),
        ])
        #expect(!NoteLocator.isTrackable(menuItem))
        #expect(NoteLocator.isTrackable(addNote()))
    }

    @Test func agentsSeeWhereTheElementIsNow() throws {
        let note = addNote()
        #expect(AgentLinkTools.noteJSON(note)["element"]?["onScreenNow"] == .null)

        let moved = CGRect(x: 400, y: 300, width: 60, height: 24)
        let found = AgentLinkTools.noteJSON(note, locations: [note.id: NoteElementLocation(frame: moved, windowOrigin: window.origin)])
        #expect(found["element"]?["onScreenNow"]?["found"] == true)
        #expect(found["element"]?["onScreenNow"]?["frame"]?["x"]?.doubleValue == 400)

        let missing = AgentLinkTools.noteJSON(note, locations: [note.id: NoteElementLocation(frame: moved, windowOrigin: nil, isMissing: true)])
        #expect(missing["element"]?["onScreenNow"]?["found"] == false)
        #expect(missing["element"]?["onScreenNow"]?["lastSeenFrame"]?["y"]?.doubleValue == 300)
    }
}
