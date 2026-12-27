import AppKit
import CoreGraphics

// drive: small helper for staging a picture with real mouse and keyboard input.
//   drive idle                      seconds since the mouse or keyboard was last used
//   drive count                     how many real (not simulated) inputs there have been
//   drive waitidle <seconds> <max>  waits until nobody has touched the Mac for that long
//   drive front                     process id and name of the app in front
//   drive activate <pid>            brings an app back to the front
//   drive crop <l,t,w,h>            tells the backdrop which part of the screen the picture shows
//   drive pointer [x,y]             where the pointer is, or puts it back there
//   drive run <step> <step> ...     does the steps in order. Stops at once if a person uses the
//                                   Mac, so their typing never lands in the picture. Steps:
//        move:x,y  drag:x1,y1,x2,y2,ms  click:x,y  note:ms  type:words  key:return|escape|tab  wait:ms
//   Clicks stop unless one of the ALLOWED apps is what's there. Typing stops unless Loupe's note is open.
// Coordinates are points from the top left of the main screen.

let args = CommandLine.arguments
_ = NSApplication.shared
let source = CGEventSource(stateID: .privateState)
source?.localEventsSuppressionInterval = 0

func humanIdle() -> Double {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
}

/// How many times real hardware has moved, clicked, scrolled or typed. Input made here isn't
/// counted. (The idle time above can't tell: macOS resets it for simulated input too.)
func hardwareCount() -> UInt32 {
    let kinds: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged]
    return kinds.reduce(0) { $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1) }
}

/// The apps a picture is made of (ALLOWED=pid,pid). Clicks go nowhere else.
let allowed = Set((ProcessInfo.processInfo.environment["ALLOWED"] ?? "").split(separator: ",").compactMap { pid_t($0) })
/// Loupe's process (LOUPE_PID). Typing only happens while its note window is open.
let loupePID = ProcessInfo.processInfo.environment["LOUPE_PID"].flatMap { pid_t($0) }

struct WindowInfo { let pid: pid_t; let layer: Int; let frame: CGRect; let alpha: Double; let owner: String }

/// Windows on screen, front to back
func windows() -> [WindowInfo] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let bounds = w[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return WindowInfo(pid: pid, layer: w[kCGWindowLayer as String] as? Int ?? 0, frame: frame,
                          alpha: w[kCGWindowAlpha as String] as? Double ?? 1, owner: w[kCGWindowOwnerName as String] as? String ?? "?")
    }
}

/// Stops unless the frontmost window at this spot belongs to the picture
func requireOurs(_ p: CGPoint) {
    guard !allowed.isEmpty else { print("STOPPED: no ALLOWED apps given"); exit(8) }
    // The system's own full-screen layers (Dock, cursor, capture) sit far above app windows and pass clicks on
    guard let top = windows().first(where: { $0.layer >= 0 && $0.layer < 20 && $0.alpha > 0.01 && $0.frame.contains(p) }) else {
        print("STOPPED: nothing of ours at \(p)"); exit(8)
    }
    guard allowed.contains(top.pid) else { print("STOPPED: \(top.owner) is in front at \(p)"); exit(8) }
}

func noteIsOpen() -> Bool {
    guard let loupePID else { return false }
    // The note sits two levels above ordinary floating windows (5). The overlay over the sample can be
    // just as wide, but sits lower (3).
    return windows().contains { $0.pid == loupePID && $0.layer == 5 && abs($0.frame.width - 340) < 2 && $0.frame.height > 100 }
}

/// Stops unless Loupe's note window is open and one of the picture's apps is in front
func requireNote() {
    guard noteIsOpen() else { print("STOPPED: no note window is open, so nothing was typed"); exit(8) }
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
    guard allowed.contains(front) else { print("STOPPED: another app is in front, so nothing was typed"); exit(8) }
}

func sleepMs(_ ms: Double) { usleep(useconds_t(ms * 1000)) }

func mouse(_ type: CGEventType, _ p: CGPoint, clicks: Int64 = 1) {
    let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
    e?.setIntegerValueField(.mouseEventClickState, value: clicks)
    e?.post(tap: .cgSessionEventTap)
}

func key(_ code: CGKeyCode) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        e?.flags = []
        e?.post(tap: .cgSessionEventTap)
        sleepMs(30)
    }
}

func type(_ text: String) {
    for ch in text {
        let u = Array(String(ch).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            e?.flags = []
            e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            e?.post(tap: .cgSessionEventTap)
        }
        sleepMs(12)
    }
}

guard args.count > 1 else { print("see the top of drive.swift"); exit(2) }
switch args[1] {
case "idle":
    print(String(format: "%.1f", humanIdle()))
case "count":
    print(hardwareCount())
case "waitidle":
    let need = Double(args[2])!, limit = Double(args[3])!
    let start = Date()
    while humanIdle() < need {
        if Date().timeIntervalSince(start) > limit { print("still in use after \(Int(limit)) s"); exit(3) }
        usleep(500_000)
    }
    print("idle for", Int(humanIdle()), "s")
case "front":
    let a = NSWorkspace.shared.frontmostApplication
    print(a?.processIdentifier ?? -1, a?.localizedName ?? "none")
case "at":
    let n = args[2].split(separator: ",").compactMap { Double($0) }
    for w in windows().filter({ $0.frame.contains(CGPoint(x: n[0], y: n[1])) }).prefix(4) { print(w.pid, w.owner, "layer", w.layer, w.frame) }
case "others":
    // Windows in front of the backdrop, inside this part of the screen, that aren't the picture's own.
    // They can't be in the picture itself, but the note's glass could pick up their colours.
    let n = args[2].split(separator: ",").compactMap { Double($0) }
    let area = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    let back = ProcessInfo.processInfo.environment["BACK_PID"].flatMap { pid_t($0) }
    for w in windows() {
        if w.pid == back { break }
        if !allowed.contains(w.pid), w.layer < 20, w.alpha > 0.01, w.frame.intersects(area) { print(w.owner, "layer", w.layer, w.frame) }
    }
case "strangers":
    // Every window in front of the backdrop in this part of the screen that isn't ours, on any level.
    // For pictures of the screen itself, where anything in front would show.
    let sn = args[2].split(separator: ",").compactMap { Double($0) }
    let sarea = CGRect(x: sn[0], y: sn[1], width: sn[2], height: sn[3])
    let sback = ProcessInfo.processInfo.environment["BACK_PID"].flatMap { pid_t($0) }
    for w in windows() {
        if w.pid == sback { break }
        // The pointer is a window of its own, and pictures leave it out
        if w.layer == Int(CGWindowLevelForKey(.cursorWindow)) { continue }
        if !allowed.contains(w.pid), w.alpha > 0.01, w.frame.intersects(sarea) { print(w.owner, "layer", w.layer, w.frame) }
    }
case "crop":
    DistributedNotificationCenter.default().postNotificationName(Notification.Name("dev.loupe.stage.crop"), object: args[2], userInfo: nil, deliverImmediately: true)
case "pointer":
    // Where the pointer is, or with x,y: puts it there
    if args.count > 2 {
        let n = args[2].split(separator: ",").compactMap { Double($0) }
        CGWarpMouseCursorPosition(CGPoint(x: n[0], y: n[1]))
    } else {
        let p = CGEvent(source: nil)?.location ?? .zero
        print("\(p.x),\(p.y)")
    }
case "activate":
    if let a = NSRunningApplication(processIdentifier: pid_t(args[2])!) { print(a.activate(options: [])) }
case "run":
    let baseline = ProcessInfo.processInfo.environment["BASELINE"].flatMap(UInt32.init) ?? hardwareCount()
    func check() {
        if hardwareCount() != baseline { print("STOPPED: someone is using the Mac"); exit(9) }
    }
    for step in args.dropFirst(2) {
        check()
        let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
        let rest = parts.count > 1 ? parts[1] : ""
        let n = rest.split(separator: ",").compactMap { Double($0) }
        switch parts[0] {
        case "move":
            mouse(.mouseMoved, CGPoint(x: n[0], y: n[1])); sleepMs(80)
        case "click":
            let p = CGPoint(x: n[0], y: n[1])
            requireOurs(p)
            mouse(.mouseMoved, p); sleepMs(120)
            mouse(.leftMouseDown, p); sleepMs(60); mouse(.leftMouseUp, p); sleepMs(120)
        case "drag":
            let a = CGPoint(x: n[0], y: n[1]), b = CGPoint(x: n[2], y: n[3])
            let steps = max(12, Int(n[4] / 16))
            requireOurs(a); requireOurs(b)
            mouse(.mouseMoved, a); sleepMs(150)
            mouse(.leftMouseDown, a); sleepMs(60)
            for i in 1...steps {
                check()
                let t = Double(i) / Double(steps)
                mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                sleepMs(n[4] / Double(steps))
            }
            sleepMs(250)
            mouse(.leftMouseUp, b); sleepMs(150)
        case "type": requireNote(); type(rest)
        case "note":
            // Waits for the note window to open (note:1500) and stops if it doesn't
            var left = n.first ?? 1500
            while !noteIsOpen() && left > 0 { sleepMs(50); left -= 50; check() }
            guard noteIsOpen() else { print("STOPPED: the note window didn't open"); exit(8) }
            sleepMs(300)
        case "key":
            requireNote()
            key(["return": 36, "escape": 53, "tab": 48][rest] ?? 36)
        case "wait":
            var left = n[0]
            while left > 0 { let s = min(left, 100); sleepMs(s); left -= s; check() }
        default: print("unknown step", step); exit(2)
        }
    }
    print("done")
default: print("unknown command"); exit(2)
}
