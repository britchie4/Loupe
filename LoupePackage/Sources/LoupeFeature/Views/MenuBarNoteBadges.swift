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

    private var windows: [(window: NSWindow, view: NSHostingView<MenuBarNoteCountView>)] = []
    private var shown: [Badge] = []

    nonisolated static let badgeHeight: CGFloat = 16

    /// Show these badges, replacing any shown before
    func show(_ badges: [Badge]) {
        guard badges != shown else { return }
        shown = badges

        while windows.count > badges.count {
            windows.removeLast().window.orderOut(nil)
        }
        for (index, badge) in badges.enumerated() {
            let content = MenuBarNoteCountView(count: badge.count, allFinished: badge.allFinished)
            if index == windows.count {
                windows.append(Self.makeWindow(showing: content))
            } else if windows[index].view.rootView != content {
                // Only a new count or color needs new content; a moved icon just moves the window
                windows[index].view.rootView = content
            }
            let (window, hosting) = windows[index]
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

    /// Where a badge sits: over the top-right corner of its icon, in AppKit screen coordinates.
    /// Nil when the icon isn't on any screen, as when a full-screen app hides the menu bar.
    static func screenFrame(forBadgeOn iconFrame: CGRect, width: CGFloat) -> CGRect? {
        screenFrame(
            forBadgeOn: iconFrame,
            width: width,
            primaryHeight: NSScreen.primaryScreenHeight,
            screenFrames: NSScreen.screens.map(\.frame)
        )
    }

    /// - Parameters:
    ///   - primaryHeight: The primary screen's height, for turning AX coordinates into AppKit's
    ///   - screenFrames: Every screen's frame, in AppKit coordinates
    nonisolated static func screenFrame(forBadgeOn iconFrame: CGRect, width: CGFloat, primaryHeight: CGFloat, screenFrames: [CGRect]) -> CGRect? {
        guard primaryHeight > 0 else { return nil }
        let icon = CGRect(x: iconFrame.minX, y: primaryHeight - iconFrame.maxY, width: iconFrame.width, height: iconFrame.height)
        guard screenFrames.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(icon) }) else { return nil }
        return CGRect(x: iconFrame.maxX - 4 - width / 2, y: icon.maxY - badgeHeight, width: width, height: badgeHeight)
    }

    private static func makeWindow(showing content: MenuBarNoteCountView) -> (window: NSWindow, view: NSHostingView<MenuBarNoteCountView>) {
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
        // Not on full-screen Spaces, where the menu bar is hidden
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let view = NSHostingView(rootView: content)
        window.contentView = view
        return (window, view)
    }
}

/// The count shown on a menu bar icon
struct MenuBarNoteCountView: View, Equatable {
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
