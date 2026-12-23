import AppKit
@preconcurrency import ApplicationServices

// MARK: - Menu bar apps in the app list

/// Which apps without a Dock icon belong in the app picker. Apps that live only in the menu
/// bar (an icon that opens a menu or panel) run as "accessory" apps, which the picker used to
/// leave out. Loupe lists them, except Apple's own helpers and the helpers web-based apps keep
/// in their Frameworks folder. A menu bar app can run its icon from a helper inside its own
/// bundle (a login item), so other nested apps stay. Loupe doesn't ask whether the icon is
/// showing: macOS hides icons that don't fit in a crowded menu bar.
enum MenuBarAppFilter {
    static func isCandidate(bundleIdentifier: String?, bundleURL: URL?) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty,
              // Apple's helpers (Passwords, Xcode's services and so on) can't be changed
              !bundleIdentifier.hasPrefix("com.apple."),
              let bundleURL, bundleURL.pathExtension == "app" else { return false }
        // A helper inside another app's Frameworks folder, such as an Electron app's renderer
        let folders = bundleURL.deletingLastPathComponent().pathComponents
        guard let outerApp = folders.firstIndex(where: { $0.hasSuffix(".app") }) else { return true }
        return !folders[outerApp...].contains("Frameworks")
    }
}

// MARK: - Where the menu bar is

/// Where each display's menu bar is, in AX coordinates (top-left origin of the primary screen)
enum MenuBarGeometry {
    /// How far below a menu bar a window's top can be and still hang from it, as a menu bar
    /// app's panel does
    static let hangingRoom: CGFloat = 24

    /// Each display's menu bar strip right now
    @MainActor
    static func currentStrips() -> [CGRect] {
        let primaryHeight = NSScreen.primaryScreenHeight
        return NSScreen.screens.map { screen in
            // The visible frame leaves out the menu bar; with an auto-hiding menu bar it doesn't,
            // so assume the usual height then
            let height = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
            return CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY, width: screen.frame.width, height: height)
        }
    }

    /// The window sits inside a menu bar. Some macOS versions draw each menu bar icon as a
    /// window of the app that owns it, at the status bar's level, which isn't an open menu.
    static func isInMenuBar(_ frame: CGRect, strips: [CGRect]) -> Bool {
        strips.contains { $0.insetBy(dx: 0, dy: -2).contains(frame) }
    }

    /// The window hangs from a menu bar, as a menu bar app's panel does, rather than sitting
    /// out on the screen like a Settings window
    static func hangsFromMenuBar(_ frame: CGRect, strips: [CGRect]) -> Bool {
        strips.contains { strip in
            frame.minX < strip.maxX && frame.maxX > strip.minX
                && frame.maxY > strip.maxY && frame.minY <= strip.maxY + hangingRoom
        }
    }
}

// MARK: - Open menus and dropdowns

/// A menu, dropdown or menu bar panel the inspected app has open
struct MenuSurface: Equatable, Sendable {
    /// Everything the app has open, in AX coordinates (top-left origin). Includes the menus'
    /// shadows, so it's a little larger than the menus themselves.
    var frame: CGRect
    /// The highest window level among them, so Loupe can draw just above
    var layer: Int
}

/// Finds the menus and dropdowns an app has open, from the window server's list of windows.
/// Menus aren't windows to the Accessibility API, but they are to the window server, at a
/// level above ordinary windows (pop-up menus are 101).
enum MenuSurfaceFinder {
    /// One on-screen window, as the window server reports it
    struct WindowInfo: Equatable, Sendable {
        var pid: pid_t
        var layer: Int
        /// In AX coordinates (top-left origin of the primary screen)
        var bounds: CGRect
        var alpha: Double = 1
    }

    /// Window levels from here up are menus and dropdowns (main menu 24, status bar 25,
    /// pop-up menus 101). Ordinary and floating windows sit below; tooltips (200) and anything
    /// above stay out.
    static let menuLayers = 20..<200

    /// The app's open menus and dropdowns, or nil when it has none
    /// - Parameters:
    ///   - isMenuBarOnly: The app lives only in the menu bar, so a panel hanging from the menu
    ///     bar counts too, at whatever level it opens. Its other windows (a Settings window) don't.
    ///   - menuBarStrips: Where each display's menu bar is (`MenuBarGeometry.currentStrips()`)
    static func surface(in windows: [WindowInfo], pid: pid_t, isMenuBarOnly: Bool, menuBarStrips: [CGRect]) -> MenuSurface? {
        let open = windows.filter { window in
            guard window.pid == pid, window.alpha > 0, window.bounds.width > 1, window.bounds.height > 1,
                  window.layer < menuLayers.upperBound,
                  // A menu bar icon drawn as a window, not an open menu
                  !MenuBarGeometry.isInMenuBar(window.bounds, strips: menuBarStrips) else { return false }
            return menuLayers.contains(window.layer)
                || (isMenuBarOnly && window.layer >= 0 && MenuBarGeometry.hangsFromMenuBar(window.bounds, strips: menuBarStrips))
        }
        guard let first = open.first else { return nil }
        let frame = open.dropFirst().reduce(first.bounds) { $0.union($1.bounds) }
        return MenuSurface(frame: frame, layer: open.map(\.layer).max() ?? first.layer)
    }

    /// The app's open menus and dropdowns right now
    static func current(pid: pid_t, isMenuBarOnly: Bool, menuBarStrips: [CGRect]) -> MenuSurface? {
        surface(in: onScreenWindows(of: pid), pid: pid, isMenuBarOnly: isMenuBarOnly, menuBarStrips: menuBarStrips)
    }

    /// The app's on-screen windows, from the window server. Other apps' windows are skipped
    /// before their bounds are read, since this runs several times a second.
    static func onScreenWindows(of ownerPID: pid_t) -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownerPID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
            // The window server reports bounds with a top-left origin, as the Accessibility API does
            return WindowInfo(pid: pid, layer: layer, bounds: bounds, alpha: info[kCGWindowAlpha as String] as? Double ?? 1)
        }
    }
}

// MARK: - Notes inside menus and dropdowns

/// One of the inspected app's icons in the menu bar
struct MenuBarItemIcon: Equatable, Sendable {
    /// The icon's accessibility title or description, which notes inside its menu remember
    var name: String?
    /// In AX coordinates (top-left origin)
    var frame: CGRect
}

/// Notes inside a menu or dropdown can only sit on their item while it's open. While it's
/// closed, Loupe counts them on the menu bar icon they belong to.
enum MenuBarNoteGrouping {
    /// Whether a note is on something inside a menu or dropdown: a menu item, or something in a
    /// menu-bar-only app's panel (a window hanging from the menu bar)
    static func isInDropdown(_ note: Annotation, appIsMenuBarOnly: Bool, menuBarStrips: [CGRect]) -> Bool {
        if !NoteLocator.isTrackable(note) { return true }
        guard appIsMenuBarOnly else { return false }
        return note.windowFrame.map { MenuBarGeometry.hangsFromMenuBar($0, strips: menuBarStrips) } ?? true
    }

    /// The name of the menu bar item a note's menu hangs from, if the note is in a menu
    static func menuBarItemName(for note: Annotation) -> String? {
        guard let item = note.hierarchyPath.last(where: { $0.role == "AXMenuBarItem" }) else { return nil }
        return ElementKind.accessibleName(title: item.title, description: item.description)
    }

    /// Which of the app's menu bar icons a note's menu opens from. A note from a menu bar item
    /// that isn't one of the icons (an app's own File or Edit menu) has none. A menu-bar-only
    /// app's panel notes, which don't name an icon, go on its first icon.
    static func iconIndex(for note: Annotation, icons: [MenuBarItemIcon], appIsMenuBarOnly: Bool) -> Int? {
        guard !icons.isEmpty else { return nil }
        let named = menuBarItemName(for: note).flatMap { name in icons.firstIndex { $0.name == name } }
        return named ?? (appIsMenuBarOnly ? 0 : nil)
    }

    /// How many notes to show on each icon, by the icon's position in `icons`
    /// - Parameters:
    ///   - notes: The app's notes that are inside its menus and dropdowns
    ///   - icons: The app's menu bar icons, in the order the menu bar reports them
    /// - Returns: Counts by icon index (see `iconIndex(for:icons:appIsMenuBarOnly:)`)
    static func counts(for notes: [Annotation], icons: [MenuBarItemIcon], appIsMenuBarOnly: Bool) -> [Int: (open: Int, total: Int)] {
        var counts: [Int: (open: Int, total: Int)] = [:]
        for note in notes {
            guard let index = iconIndex(for: note, icons: icons, appIsMenuBarOnly: appIsMenuBarOnly) else { continue }
            var count = counts[index] ?? (0, 0)
            count.total += 1
            if note.status.isOpen { count.open += 1 }
            counts[index] = count
        }
        return counts
    }

    /// The app's menu bar icons right now. Reads only.
    static func icons(of app: AXUIElement) -> [MenuBarItemIcon] {
        let reader = AXReader()
        guard let extras = reader.element(app, "AXExtrasMenuBar") else { return [] }
        return reader.children(of: extras).compactMap { item in
            guard let frame = reader.frame(item), !frame.isEmpty else { return nil }
            let name = ElementKind.accessibleName(
                title: reader.string(item, kAXTitleAttribute),
                description: reader.string(item, kAXDescriptionAttribute)
            )
            return MenuBarItemIcon(name: name, frame: frame)
        }
    }
}
