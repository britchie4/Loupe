import AppKit
import SwiftUI

// A plain window in the brand's gradient, to stand behind the sample app so nothing of the
// desktop is in a picture. Never takes the keyboard.
//   -left 0 -top 60 -width 1470 -height 860     where it goes (points, from the top left)
//   -look light | dark                          paper gradient, or ink
//   -crop 60,60,900,660                         the part of the screen the picture will show. The gradient
//                                               runs across that part, and its end colours go on beyond it.
// While it runs, `drive crop <left,top,width,height>` moves the gradient without touching the window order.

private let options = UserDefaults.standard

final class Crop: ObservableObject {
    /// In the backdrop window's own points, from its top left
    @Published var rect: CGRect?
}

struct Gradient135: View {
    let isDark: Bool
    @ObservedObject var crop: Crop
    var body: some View {
        // The website's `.scene` gradient: 135deg, #ffcdbb, #f5e8d9 48%, #d2e0f7
        GeometryReader { space in
            let c = crop.rect ?? CGRect(origin: .zero, size: space.size)
            // CSS angles keep corner to corner coverage: half the line is (w + h) / 2 * sin 45
            let half = (c.width + c.height) / 4
            let start = UnitPoint(x: (c.midX - half) / space.size.width, y: (c.midY - half) / space.size.height)
            let end = UnitPoint(x: (c.midX + half) / space.size.width, y: (c.midY + half) / space.size.height)
            LinearGradient(stops: isDark
                ? [.init(color: Color(.sRGB, red: 0.23, green: 0.13, blue: 0.12), location: 0),
                   .init(color: Color(.sRGB, red: 0.10, green: 0.11, blue: 0.14), location: 0.5),
                   .init(color: Color(.sRGB, red: 0.10, green: 0.14, blue: 0.21), location: 1)]
                : [.init(color: Color(.sRGB, red: 1, green: 205 / 255, blue: 187 / 255), location: 0),
                   .init(color: Color(.sRGB, red: 245 / 255, green: 232 / 255, blue: 217 / 255), location: 0.48),
                   .init(color: Color(.sRGB, red: 210 / 255, green: 224 / 255, blue: 247 / 255), location: 1)],
                startPoint: start, endPoint: end)
        }
    }
}

final class BackdropWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes clicks, so they can't reach whatever is behind, but never comes forward for one
final class BackdropView: NSView {
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func hitTest(_ point: NSPoint) -> NSView? { self }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let crop = Crop()

    func setCrop(_ text: String) {
        let n = text.split(separator: ",").compactMap { Double($0) }
        guard n.count == 4 else { return }
        crop.rect = CGRect(x: n[0] - options.double(forKey: "left"), y: n[1] - options.double(forKey: "top"), width: n[2], height: n[3])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screen = NSScreen.screens[0].frame
        let w = options.double(forKey: "width"), h = options.double(forKey: "height")
        let frame = NSRect(x: options.double(forKey: "left"), y: screen.maxY - options.double(forKey: "top") - h, width: w, height: h)
        window = BackdropWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Backdrop"
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        let view = BackdropView(frame: NSRect(origin: .zero, size: frame.size))
        let gradient = NSHostingView(rootView: Gradient135(isDark: options.string(forKey: "look") == "dark", crop: crop))
        gradient.frame = view.bounds
        gradient.autoresizingMask = [.width, .height]
        view.addSubview(gradient)
        window.contentView = view
        (window as? NSPanel)?.hidesOnDeactivate = false
        window.setFrame(frame, display: true)
        if let text = options.string(forKey: "crop") { setCrop(text) }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.loupe.stage.crop"), object: nil, queue: .main) { [weak self] note in
            if let text = note.object as? String { self?.setCrop(text) }
        }
        // -back YES: behind everything, for captures that shouldn't disturb the screen
        if options.bool(forKey: "back") { window.orderBack(nil) } else { window.orderFrontRegardless() }
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
