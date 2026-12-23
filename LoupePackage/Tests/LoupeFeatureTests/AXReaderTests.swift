import Testing
import Foundation
import ApplicationServices
@testable import LoupeFeature

/// Reading the inspected app without getting stuck on it
struct AXReaderTests {

    @Test func onlyALongUnansweredReadMeansTheAppIsStuck() {
        #expect(AXReader.isUnanswered(.cannotComplete, after: .milliseconds(1500)))
        // Some apps refuse a few attributes at once with the same error
        #expect(!AXReader.isUnanswered(.cannotComplete, after: .milliseconds(2)))
        #expect(!AXReader.isUnanswered(.success, after: .milliseconds(1500)))
        #expect(!AXReader.isUnanswered(.attributeUnsupported, after: .milliseconds(1500)))
    }

    @Test func aPassStopsWhenItsTimeIsUp() {
        let reader = AXReader(timeLimit: .zero)
        #expect(reader.string(AXUIElementCreateSystemWide(), kAXRoleAttribute) == nil)
        #expect(reader.stop == .outOfTime)
    }

    @Test func attributeValuesReadAsText() {
        var point = CGPoint(x: 12.4, y: -3)
        var size = CGSize(width: 60, height: CGFloat.infinity)
        #expect(AXReader.text(for: "Save" as CFString) == "Save")
        #expect(AXReader.text(for: kCFBooleanTrue) == "true")
        #expect(AXReader.text(for: 3 as CFNumber) == "3")
        #expect(AXReader.text(for: ["a", "b"] as CFArray) == "2 items")
        #expect(AXReader.text(for: URL(string: "https://example.com")! as CFURL) == "https://example.com")
        #expect(AXReader.text(for: AXValueCreate(.cgPoint, &point)!) == "x=12, y=-3")
        #expect(AXReader.text(for: AXValueCreate(.cgSize, &size)!) == "w=60, h=inf")
    }

    @Test func longTextIsKeptToOneShortLine() {
        #expect(AXReader.text(for: "one\ntwo" as CFString) == "one two")
        let document = String(repeating: "a", count: 5000)
        #expect(AXReader.text(for: document as CFString).count == AXReader.attributeTextLimit + 1)
    }
}

/// The overlay follows every display frame only while something is moving
struct TrackingSpeedTests {
    private let now = Date()

    private func follows(menu: Bool = false, mouseDown: Bool = false, movedUntil: Date = .distantPast) -> Bool {
        OverlayWindowController.followsEveryFrame(
            isMenuOpen: menu, isMouseButtonDown: mouseDown, smoothTrackingEnd: movedUntil, now: now
        )
    }

    @Test func restsWhenNothingMoves() {
        #expect(!follows())
        #expect(!follows(movedUntil: now.addingTimeInterval(-1)))
    }

    @Test func followsDragsMovesAndMenus() {
        #expect(follows(menu: true))
        #expect(follows(mouseDown: true))
        #expect(follows(movedUntil: now.addingTimeInterval(0.5)))
    }
}
