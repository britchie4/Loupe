import Testing
import AppKit
@testable import LoupeFeature

/// Who has the keyboard after a click outside a note with unsaved text
@MainActor
struct NoteKeyboardTests {
    private let mac = FakeMac()
    private let keyboard: NoteKeyboard

    init() {
        keyboard = NoteKeyboard(inspectedApp: FakeMac.inspectedApp, surroundings: mac)
    }

    /// A mouse event as it arrives when it was meant for another app
    private func mouse(_ type: NSEvent.EventType, at point: NSPoint = .zero, clicks: Int = 1, holding keys: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: keys, timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// Click in the inspected app, which takes the keyboard, and see it through to the end
    private func click(to end: NSPoint = .zero, clicks: Int = 1, holding keys: NSEvent.ModifierFlags = []) async {
        keyboard.mouseWentDown(mouse(.leftMouseDown, clicks: clicks, holding: keys))
        mac.noteHasKeyboard = false
        keyboard.mouseWentUp(mouse(.leftMouseUp, at: end, clicks: clicks, holding: keys))
        await keyboard.task?.value
    }

    // MARK: Plain clicks

    @Test func typingComesBackToTheNoteRightAfterAClick() async {
        await click()
        #expect(mac.noteHasKeyboard)
        #expect(mac.takenAt == [50])
    }

    @Test func aShakyClickIsStillAClick() async {
        mac.selectedText = true
        await click(to: NSPoint(x: 2, y: 3))
        #expect(mac.takenAt == [50])
    }

    @Test func theNoteWaitsForTheButtonToComeUp() async {
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        mac.noteHasKeyboard = false
        #expect(keyboard.task == nil)
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await keyboard.task?.value
        #expect(mac.noteHasKeyboard)
    }

    @Test func anAppThatTakesTheKeyboardLateLosesItAgain() async {
        mac.at(200) { $0.noteHasKeyboard = false }
        await click()
        #expect(mac.takenAt == [50, 250])
        #expect(mac.noteHasKeyboard)
    }

    @Test func theNoteStopsAskingAfterAMoment() async {
        mac.keepsTakingKeyboard = true
        await click()
        #expect(mac.broughtToFrontAt.isEmpty)
        #expect(mac.time == 500)
        #expect(mac.takenAt.count == 5)
    }

    @Test func clicksOutsideTheInspectedAppAreLeftAlone() async {
        mac.clicked?.app = 999
        await click()
        #expect(mac.takenAt.isEmpty)
        mac.clicked = nil
        await click()
        #expect(mac.takenAt.isEmpty)
    }

    // MARK: Selecting text to copy

    @Test func draggingAcrossTextLeavesTheKeyboardWithTheAppUntilACopy() async {
        mac.selectedText = true
        mac.at(3_000) {
            #expect(!$0.noteHasKeyboard)
            $0.copyCount += 1
        }
        await click(to: NSPoint(x: 80, y: 0))
        #expect(mac.broughtToFrontAt.isEmpty)
        #expect(mac.takenAt == [mac.copiedAt])
        #expect(mac.noteHasKeyboard)
    }

    @Test func theAppGetsTheKeyboardIfTheDragDidNotGiveItThat() async {
        mac.selectedText = true
        mac.at(1_000) {
            #expect(!$0.noteHasKeyboard)
            $0.copyCount += 1
        }
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        keyboard.mouseWentUp(mouse(.leftMouseUp, at: NSPoint(x: 80, y: 0)))
        await keyboard.task?.value
        #expect(mac.broughtToFrontAt == [150])
        #expect(mac.takenAt == [mac.copiedAt])
    }

    @Test(arguments: [2, 3]) func doubleAndTripleClicksOnTextWaitForACopyToo(clicks: Int) async {
        mac.selectedText = true
        mac.at(1_000) { $0.copyCount += 1 }
        await click(clicks: clicks)
        #expect(mac.takenAt == [mac.copiedAt])
    }

    @Test func shiftClickExtendsASelection() async {
        mac.selectedText = true
        mac.at(1_000) { $0.copyCount += 1 }
        await click(holding: .shift)
        #expect(mac.takenAt == [mac.copiedAt])
    }

    @Test func aCopyBeforeTheAppAnswersStillCounts() async {
        mac.selectedText = true
        mac.at(50) { $0.copyCount += 1 }
        await click(clicks: 2)
        #expect(mac.noteHasKeyboard)
        #expect(mac.time < 1_000)
    }

    @Test func aDragThatSelectsNothingGivesTheKeyboardBack() async {
        await click(to: NSPoint(x: 80, y: 0))
        #expect(mac.noteHasKeyboard)
        #expect(mac.time < 1_000)
    }

    @Test func movingTheAppsWindowIsNotASelection() async {
        mac.selectedText = true
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        mac.noteHasKeyboard = false
        mac.clicked?.frame.origin.x += 80
        keyboard.mouseWentUp(mouse(.leftMouseUp, at: NSPoint(x: 80, y: 0)))
        await keyboard.task?.value
        #expect(mac.takenAt == [50])
    }

    @Test func clickingBackIntoTheNoteEndsTheWait() async {
        mac.selectedText = true
        mac.at(500) { $0.noteHasKeyboard = true }
        mac.at(1_000) { $0.noteHasKeyboard = false }
        await click(clicks: 2)
        #expect(mac.time < 1_000)
        #expect(mac.takenAt.isEmpty)
    }

    @Test func droppingSomethingIsNotASelection() async {
        // Text moved by dragging it stays selected, so typing would replace it
        mac.selectedText = true
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        mac.noteHasKeyboard = false
        mac.dragCount += 1
        keyboard.mouseWentUp(mouse(.leftMouseUp, at: NSPoint(x: 80, y: 0)))
        await keyboard.task?.value
        #expect(mac.takenAt == [50])
    }

    @Test func aNoteClosedWhileTheAppAnswersStaysClosed() async {
        mac.selectedText = true
        mac.whenAsked = { [mac, keyboard] in
            mac.copyCount += 1
            keyboard.stop()
        }
        await click(clicks: 2)
        #expect(mac.takenAt.isEmpty)
    }

    // MARK: Menus

    @Test func anOpenMenuIsLeftOpen() async {
        mac.isMenuOpen = true
        mac.at(2_000) { $0.isMenuOpen = false }
        await click()
        #expect(mac.takenAt == [2_050])
        #expect(mac.noteHasKeyboard)
    }

    @Test func aMenuThatIsSlowToOpenIsLeftOpenToo() async {
        mac.isBusyUntil = 400
        mac.at(430) { $0.isMenuOpen = true }
        mac.at(2_000) { $0.isMenuOpen = false }
        await click()
        #expect(mac.takenAt.count == 1)
        #expect(mac.takenAt[0] > 2_000)
    }

    @Test func aMenuThatOpensALittleLateIsLeftOpenToo() async {
        // It takes the keyboard just before it shows
        mac.at(200) { $0.noteHasKeyboard = false }
        mac.at(250) { $0.isMenuOpen = true }
        mac.at(2_000) { $0.isMenuOpen = false }
        await click()
        #expect(mac.takenAt == [50, 2_050])
    }

    @Test(arguments: [NSEvent.EventType.rightMouseUp, .leftMouseUp]) func aRightClickGivesItsMenuTimeToOpen(up: NSEvent.EventType) async {
        mac.at(250) { $0.isMenuOpen = true }
        mac.at(2_000) { $0.isMenuOpen = false }
        keyboard.mouseWentDown(mouse(.rightMouseDown))
        mac.noteHasKeyboard = false
        keyboard.mouseWentUp(mouse(up, holding: up == .leftMouseUp ? .control : []))
        await keyboard.task?.value
        #expect(mac.takenAt == [2_050])
    }

    @Test func copyingFromARightClickMenuBringsTypingBack() async {
        mac.selectedText = true
        mac.at(1_000) { _ in keyboard.mouseWentDown(mouse(.rightMouseDown)) }
        await click(clicks: 2)
        mac.isMenuOpen = true
        mac.at(2_000) {
            $0.copyCount += 1
            $0.isMenuOpen = false
        }
        keyboard.mouseWentUp(mouse(.rightMouseUp))
        await keyboard.task?.value
        #expect(mac.takenAt == [2_050])
    }

    @Test func draggingToAMenuItemIsNotASelection() async {
        mac.selectedText = true
        mac.isMenuOpen = true
        mac.at(100) { $0.isMenuOpen = false }
        await click(to: NSPoint(x: 0, y: 60))
        #expect(mac.takenAt == [150])
    }

    // MARK: Coming back from another app

    @Test func theCursorIsInTheNoteRightAwayAfterSwitchingBack() async {
        mac.isNoteOnScreen = false
        await comeBack()
        #expect(mac.takenAt == [0])
        #expect(mac.noteHasKeyboard)
    }

    @Test func anAppThatTakesTheKeyboardAsItComesForwardLosesItAgain() async {
        mac.isNoteOnScreen = false
        mac.at(100) { $0.noteHasKeyboard = false }
        await comeBack()
        #expect(mac.takenAt == [0, 150])
        #expect(mac.noteHasKeyboard)
    }

    @Test func theAppHandlesTheClickThatBroughtThePersonBackFirst() async {
        mac.isNoteOnScreen = false
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await comeBack()
        #expect(mac.takenAt == [50])
        #expect(mac.noteHasKeyboard)
    }

    @Test func aMenuOpenedByComingBackIsLeftOpen() async {
        mac.isNoteOnScreen = false
        mac.isBusyUntil = 400
        mac.at(430) { $0.isMenuOpen = true }
        mac.at(2_000) { $0.isMenuOpen = false }
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await comeBack()
        #expect(mac.takenAt.count == 1)
        #expect(mac.takenAt[0] > 2_000)
    }

    @Test func comingBackWithTheButtonStillDownWaitsForItToComeUp() async {
        mac.isNoteOnScreen = false
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        await comeBack()
        #expect(keyboard.task == nil)
        #expect(mac.takenAt.isEmpty)
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await keyboard.task?.value
        #expect(mac.takenAt == [50])
    }

    @Test func comingBackByDraggingAcrossTextWaitsForACopy() async {
        mac.isNoteOnScreen = false
        mac.selectedText = true
        mac.at(1_000) { $0.copyCount += 1 }
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        await comeBack()
        keyboard.mouseWentUp(mouse(.leftMouseUp, at: NSPoint(x: 80, y: 0)))
        await keyboard.task?.value
        #expect(mac.takenAt == [mac.copiedAt])
    }

    /// The app may come forward only after the click is over
    @Test func theNoteTakesTheKeyboardOnceItIsBack() async {
        mac.isNoteOnScreen = false
        mac.at(170) { $0.isNoteOnScreen = true }
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await keyboard.task?.value
        #expect(mac.takenAt.count == 1)
        #expect(mac.takenAt[0] >= 170)
        #expect(mac.noteHasKeyboard)
    }

    /// ⌘-clicking in a background app doesn't bring it forward
    @Test func anEarlierClickInTheAppDoesNotCountAsComingBack() async {
        mac.isNoteOnScreen = false
        keyboard.mouseWentDown(mouse(.leftMouseDown, holding: .command))
        keyboard.mouseWentUp(mouse(.leftMouseUp, holding: .command))
        await keyboard.task?.value
        #expect(mac.takenAt.isEmpty)
        let cameBackAt = mac.time
        await comeBack()
        #expect(mac.takenAt == [cameBackAt])
    }

    @Test func aClickInAnotherAppDoesNotKeepTheCursorOutOfTheNote() async {
        mac.isNoteOnScreen = false
        mac.clicked?.app = 999
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        await comeBack()
        #expect(mac.takenAt == [0])
    }

    @Test func leavingAgainStopsTheNoteFromTakingTheKeyboard() async {
        mac.isNoteOnScreen = false
        mac.whenWaitedFor = { [keyboard] in keyboard.stop() }
        keyboard.mouseWentDown(mouse(.leftMouseDown))
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await comeBack()
        #expect(mac.takenAt.isEmpty)
    }

    /// The app is in front again, and the note with it
    private func comeBack() async {
        mac.isNoteOnScreen = true
        keyboard.noteCameBack()
        await keyboard.task?.value
    }

    // MARK: The app is closed and opened again

    /// It comes to the front, and its windows open a little later
    private func openApp(windowAfter delay: Int = 300) {
        mac.frontApp = FakeMac.inspectedApp
        mac.noteHasKeyboard = false
        mac.hasWindow = false
        mac.at(mac.time + delay) {
            $0.hasWindow = true
            $0.noteHasKeyboard = false
        }
        keyboard.appIsOpening(as: FakeMac.inspectedApp)
    }

    @Test func typingGoesOnInLoupeWhenTheAppCloses() async {
        mac.frontApp = 999
        mac.noteHasKeyboard = false
        keyboard.appDidQuit()
        // At once, since the next letter may be on its way
        #expect(mac.frontApp == FakeMac.loupe)
        #expect(mac.noteHasKeyboard)
        await keyboard.task?.value
        #expect(mac.frontApp == FakeMac.loupe)
        #expect(mac.noteHasKeyboard)
    }

    @Test func theNoteKeepsAskingWhenLoupeIsRefusedAtFirst() async {
        mac.frontApp = 999
        mac.noteHasKeyboard = false
        mac.refusesLoupeUntil = 120
        keyboard.appDidQuit()
        await keyboard.task?.value
        #expect(mac.frontApp == FakeMac.loupe)
        #expect(mac.noteHasKeyboard)
        #expect(mac.time < 500)
    }

    @Test func typingGoesOnInTheNoteUntilLoupeIsInFront() async {
        mac.frontApp = 999
        mac.noteHasKeyboard = false
        mac.refusesLoupeUntil = 400
        keyboard.appDidQuit()
        #expect(mac.noteHasKeyboard)
        mac.at(100) {
            $0.noteHasKeyboard = false
            keyboard.noteLostKeyboard()
            #expect($0.noteHasKeyboard)
        }
        await keyboard.task?.value
        // From then on, it's something the person did
        mac.noteHasKeyboard = false
        keyboard.noteLostKeyboard()
        #expect(!mac.noteHasKeyboard)
    }

    @Test func goingToAnotherAppAsTheAppClosesEndsTheWatch() async {
        mac.frontApp = 999
        mac.refusesLoupeUntil = 400
        keyboard.appDidQuit()
        mac.at(100) { _ in keyboard.stop() }
        await keyboard.task?.value
        mac.noteHasKeyboard = false
        keyboard.noteLostKeyboard()
        #expect(!mac.noteHasKeyboard)
        #expect(mac.frontApp == 999)
    }

    /// macOS can bring a few apps forward before it settles, and none of them is the person's doing
    @Test func appsThatComeForwardAsTheAppClosesAreNotThePersonLeaving() async {
        keyboard.appDidQuit()
        #expect(keyboard.isTakingAppsPlace)
        mac.isMouseDown = true
        #expect(!keyboard.isTakingAppsPlace)
        mac.isMouseDown = false
        await keyboard.task?.value
        #expect(!keyboard.isTakingAppsPlace)
    }

    @Test func anAppThatIsBackAlreadyKeepsItsPlaceInFront() async {
        mac.frontApp = 999
        mac.refusesLoupeUntil = 400
        keyboard.appDidQuit()
        let takingItsPlace = keyboard.task
        mac.at(100) {
            $0.frontApp = 200
            $0.noteHasKeyboard = false
            keyboard.appIsOpening(as: 200, cameForward: true)
            #expect($0.noteHasKeyboard)
        }
        await takingItsPlace?.value
        await keyboard.opening?.value
        #expect(mac.frontApp == 200)
        #expect(mac.noteHasKeyboard)
        #expect(!keyboard.isTakingAppsPlace)
    }

    @Test func anAppThatOpensAgainDoesNotTakeTheKeyboard() async {
        openApp()
        await keyboard.opening?.value
        #expect(mac.takenAt == [0, 300])
        #expect(mac.noteHasKeyboard)
    }

    @Test func theNoteTakesTheKeyboardBackAtOnceWhileTheAppOpens() async {
        openApp()
        mac.at(600) {
            $0.noteHasKeyboard = false
            keyboard.noteLostKeyboard()
            #expect($0.noteHasKeyboard)
        }
        await keyboard.opening?.value
        // Once the app has settled, it's something the person did
        mac.noteHasKeyboard = false
        keyboard.noteLostKeyboard()
        #expect(!mac.noteHasKeyboard)
    }

    @Test func aRestartedAppIsFollowedUnderItsNewProcessID() async {
        mac.frontApp = 200
        mac.noteHasKeyboard = false
        keyboard.appIsOpening(as: 200)
        await keyboard.opening?.value
        #expect(mac.takenAt == [0])
    }

    /// The note can hear about it before macOS says which app is in front
    @Test func anAppThatJustCameForwardLosesTheKeyboardRightAway() {
        mac.frontApp = 999
        mac.noteHasKeyboard = false
        keyboard.appIsOpening(as: FakeMac.inspectedApp, cameForward: true)
        #expect(mac.takenAt == [0])
        keyboard.noteIsClosing()
    }

    @Test func aClickWhileTheAppOpensOrClosesGetsTheKeyboard() async {
        openApp()
        mac.at(600) {
            $0.isMouseDown = true
            $0.noteHasKeyboard = false
            keyboard.noteLostKeyboard()
            #expect(!$0.noteHasKeyboard)
            keyboard.mouseWentDown(mouse(.leftMouseDown))
        }
        await keyboard.opening?.value
        #expect(mac.takenAt == [0, 300])

        keyboard.appDidQuit()
        mac.noteHasKeyboard = false
        keyboard.noteLostKeyboard()
        #expect(!mac.noteHasKeyboard)
        keyboard.noteIsClosing()
    }

    @Test func theNoteWaitsForAnAppThatIsSlowToOpen() async {
        openApp(windowAfter: 9_000)
        await keyboard.opening?.value
        #expect(mac.takenAt == [0, 9_000])
        // And lets go once it's settled
        #expect(mac.time < 12_000)
    }

    @Test func anAppThatNeverOpensAWindowIsLeftAloneAfterAWhile() async {
        openApp(windowAfter: 50_000)
        await keyboard.opening?.value
        #expect(mac.time < 31_000)
    }

    @Test func aMenuInAnAppThatJustOpenedIsLeftOpen() async {
        openApp()
        mac.at(500) {
            $0.isMenuOpen = true
            $0.noteHasKeyboard = false
        }
        mac.at(1_500) { $0.isMenuOpen = false }
        await keyboard.opening?.value
        #expect(mac.takenAt == [0, 300, 1_500])
    }

    @Test func anAppThatOpensInTheBackgroundChangesNothing() async {
        openApp()
        mac.frontApp = 999
        await keyboard.opening?.value
        #expect(mac.takenAt.isEmpty)
    }

    @Test func clickingInTheAppEndsTheWatchOnIt() async {
        openApp()
        mac.at(600) {
            keyboard.mouseWentDown(mouse(.leftMouseDown))
            $0.noteHasKeyboard = false
        }
        await keyboard.opening?.value
        // Up to the click to give it back, once the button is up
        #expect(mac.takenAt == [0, 300])
        #expect(!mac.noteHasKeyboard)
    }

    @Test func aNoteClosedWhileTheAppOpensNeverTakesTheKeyboard() async {
        openApp()
        mac.at(200) { _ in keyboard.noteIsClosing() }
        await keyboard.opening?.value
        #expect(mac.takenAt == [0])
    }

    // MARK: Starting over

    @Test func aNewClickReplacesTheWaitForACopy() async {
        mac.selectedText = true
        mac.at(1_000) { _ in keyboard.mouseWentDown(mouse(.leftMouseDown)) }
        await click(clicks: 2)
        #expect(mac.takenAt.isEmpty)
        keyboard.mouseWentUp(mouse(.leftMouseUp))
        await keyboard.task?.value
        #expect(mac.noteHasKeyboard)
    }

    @Test func aClickOnTheMenuBarKeepsWaitingForTheCopy() async {
        mac.selectedText = true
        mac.at(1_000) {
            let app = $0.clicked
            $0.clicked?.app = 999
            keyboard.mouseWentDown(mouse(.leftMouseDown))
            keyboard.mouseWentUp(mouse(.leftMouseUp))
            $0.clicked = app
        }
        mac.at(2_000) { $0.copyCount += 1 }
        await click(clicks: 2)
        #expect(mac.takenAt == [mac.copiedAt])
    }

    @Test func aClosedNoteNeverTakesTheKeyboard() async {
        mac.selectedText = true
        mac.at(1_000) { _ in keyboard.stop() }
        mac.at(2_000) { $0.copyCount += 1 }
        await click(clicks: 2)
        #expect(mac.takenAt.isEmpty)
    }
}

/// A Mac that runs on its own clock, so a test can say what happens when without waiting for it
@MainActor
private final class FakeMac: NoteSurroundings {
    static let inspectedApp: pid_t = 100
    static let loupe: pid_t = 1

    /// The app in front
    var frontApp = inspectedApp
    /// macOS doesn't let Loupe come to the front before this
    var refusesLoupeUntil = 0
    var hasWindow = true
    var noteHasKeyboard = true
    /// The note is out of sight while the person uses another app
    var isNoteOnScreen = true {
        didSet { if !isNoteOnScreen { noteHasKeyboard = false } }
    }
    var clicked: ClickedWindow? = ClickedWindow(number: 1, app: inspectedApp, frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    var isMenuOpen = false
    var isMouseDown = false
    var selectedText = false
    var copyCount = 0 {
        didSet { copiedAt = time }
    }
    var dragCount = 0
    /// What happens while the app is asked about its selection
    var whenAsked: () -> Void = {}
    /// What happens while the note waits for the app to answer
    var whenWaitedFor: () -> Void = {}
    /// The app wants the keyboard back every time the note takes it
    var keepsTakingKeyboard = false

    /// Milliseconds since the start
    private(set) var time = 0
    private(set) var copiedAt = -1
    /// When the note took the keyboard
    private(set) var takenAt: [Int] = []
    private(set) var broughtToFrontAt: [Int] = []
    /// When the app can answer again
    var isBusyUntil = 0
    private var events: [(time: Int, event: (FakeMac) -> Void)] = []

    /// Have something happen after so many milliseconds
    func at(_ time: Int, _ event: @escaping (FakeMac) -> Void) {
        events.append((time, event))
    }

    func giveNoteKeyboard() {
        guard isNoteOnScreen else { return }
        takenAt.append(time)
        noteHasKeyboard = !keepsTakingKeyboard
    }

    func window(at point: NSPoint) -> ClickedWindow? { clicked }
    func frame(of window: ClickedWindow) -> CGRect? { clicked?.frame }
    func isMenuOpen(in app: pid_t) -> Bool { isMenuOpen }
    func isInFront(_ app: pid_t) -> Bool { frontApp == app }
    func hasWindow(_ app: pid_t) -> Bool { hasWindow }
    var isLoupeInFront: Bool { frontApp == Self.loupe }
    func bringLoupeToFront() {
        if time >= refusesLoupeUntil { frontApp = Self.loupe }
    }
    func isTextSelected(in app: pid_t, clickedAt point: NSPoint) async -> Bool {
        whenAsked()
        return selectedText
    }

    func waitForAnswer(from app: pid_t) async {
        whenWaitedFor()
        pass(until: isBusyUntil)
    }
    func bringToFront(_ app: pid_t) async {
        broughtToFrontAt.append(time)
        at(time + 30) { $0.noteHasKeyboard = false }
    }

    func pause(for duration: Duration) async throws {
        try Task.checkCancellation()
        let (seconds, attoseconds) = duration.components
        pass(until: time + Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000))
        // Nothing should still be waiting after a minute
        if time > 60_000 { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func pass(until time: Int) {
        self.time = max(self.time, time)
        let due = events.filter { $0.time <= self.time }
        events.removeAll { $0.time <= self.time }
        due.forEach { $0.event(self) }
    }
}
