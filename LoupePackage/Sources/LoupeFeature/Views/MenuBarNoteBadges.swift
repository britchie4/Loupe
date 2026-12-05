import SwiftUI
import AppKit

/// Small badges on the inspected app's menu bar icons, counting the notes inside each icon's
/// menu or panel while it's closed. Opening the menu shows each note on its item instead.
/// The badges never take clicks, so the icon underneath still opens its menu.
@MainActor
final class MenuBarNoteBadgesController {
    struct Badge: Equatable {
        /// The icon's frame in AX coordinates (top-left origin)
        var iconFrame: CGRect
        /// Notes still waiting for work, or every note when all of them are finished
        var count: Int
        /// Every note in this menu is done or dismissed
        var allFinished: Bool
    }

    private var windows: [NSWindow] = []
    private var shown: [Badge] = []

    static let badgeHeight: CGFloat = 16

    /// Show these badges, replacing any shown before
    func show(_ badges: [Badge]) {
        guard badges != shown else { return }
        shown = badges

        while windows.count > badges.count {
            windows.removeLast().orderOut(nil)
        }
        for (index, badge) in badges.enumerated() {
            let window: NSWindow
            if index < windows.count {
                window = windows[index]
            } else {
                window = Self.makeWindow()
                windows.append(window)
            }
            let hosting = NSHostingView(rootView: MenuBarNoteCountView(count: badge.count, allFinished: badge.allFinished))
            window.contentView = hosting
            let width = max(Self.badgeHeight, hosting.fittingSize.width)
            guard let frame = Self.screenFrame(forBadgeOn: badge.iconFrame, width: width) else {
                window.orderOut(nil)
                continue
            }
            window.setFrame(frame, display: true)
            window.orderFrontRegardless()
        }
    }

    /// Take every badge down
    func hide() {
        show([])
    }

    /// Where a badge sits: over the top-right corner of its icon, in AppKit screen coordinates
    static func screenFrame(forBadgeOn iconFrame: CGRect, width: CGFloat) -> CGRect? {
        let primaryHeight = NSScreen.primaryScreenHeight
        guard primaryHeight > 0 else { return nil }
        let centerX = iconFrame.maxX - 4
        let top = max(0, iconFrame.minY)
        return CGRect(
            x: centerX - width / 2,
            y: primaryHeight - top - badgeHeight,
            width: width,
            height: badgeHeight
        )
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: badgeHeight, height: badgeHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        // Just above the menu bar's icons, below any menu that opens
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        return window
    }
}

/// The count shown on a menu bar icon
struct MenuBarNoteCountView: View {
    let count: Int
    let allFinished: Bool

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .frame(minWidth: MenuBarNoteBadgesController.badgeHeight, minHeight: MenuBarNoteBadgesController.badgeHeight)
            .background(Capsule().fill(allFinished ? Color.green : Color.loupeBadge))
            .accessibilityElement()
            .accessibilityLabel(count == 1 ? "1 note in this menu" : "\(count) notes in this menu")
    }
}
