import AppKit
import ScreenCaptureKit

// shoot <out.png> <left> <top> <width> <height> <pid,pid,...> [scale] [windows]
// Captures that part of the main screen with only the given apps in it, with the shadows macOS
// draws around their windows. Nothing else that's open can appear, even if it's in front.
// The last argument can pick another way to capture (windows, apps), but those drop the shadows.
let a = CommandLine.arguments
guard a.count >= 7 else { print("usage: shoot out.png left top width height pids [scale] [windows]"); exit(2) }
let out = URL(fileURLWithPath: a[1])
let rect = CGRect(x: Double(a[2])!, y: Double(a[3])!, width: Double(a[4])!, height: Double(a[5])!)
let pids = Set(a[6].split(separator: ",").compactMap { pid_t($0) })
let scale = a.count > 7 ? Double(a[7])! : 2

_ = NSApplication.shared
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let windows = content.windows.filter { pids.contains($0.owningApplication?.processID ?? -1) }
        for w in windows { print("  window:", w.owningApplication?.applicationName ?? "?", "layer", w.windowLayer, w.frame, w.title ?? "") }
        let apps = content.applications.filter { pids.contains($0.processID) }
        print("  apps:", apps.map { "\($0.applicationName) \($0.processID)" }.joined(separator: ", "))
        let display = content.displays.first { $0.displayID == CGMainDisplayID() }!
        let everything = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let others = everything.applications.filter { !pids.contains($0.processID) }
        let ourIDs = Set(windows.map(\.windowID))
        let strays = everything.windows.filter { !ourIDs.contains($0.windowID) && $0.owningApplication == nil }
        print("  left out:", others.count, "other apps,", strays.count, "windows without an app")
        let filter: SCContentFilter
        switch a.last {
        case "screen": filter = SCContentFilter(display: display, excludingWindows: []) // the screen as it is, shadows included
        case "windows": filter = SCContentFilter(display: display, including: windows)
        case "apps": filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        case "except": filter = SCContentFilter(display: display, excludingWindows: everything.windows.filter { !ourIDs.contains($0.windowID) })
        default: filter = SCContentFilter(display: display, excludingApplications: others, exceptingWindows: [])
        }
        let c = SCStreamConfiguration()
        c.sourceRect = rect
        c.width = Int(rect.width * scale)
        c.height = Int(rect.height * scale)
        c.showsCursor = false
        c.captureResolution = .best
        c.colorSpaceName = CGColorSpace.sRGB
        c.ignoreShadowsDisplay = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: c)
        let rep = NSBitmapImageRep(cgImage: image)
        try rep.representation(using: .png, properties: [:])!.write(to: out)
        print("saved", out.lastPathComponent, image.width, "x", image.height)
        exit(0)
    } catch { print("failed:", error); exit(1) }
}
RunLoop.main.run()
