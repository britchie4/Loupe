import AppKit
@preconcurrency import ApplicationServices

// MARK: - Menu bar apps in the app list

/// Which apps without a Dock icon belong in the app picker. Apps that live only in the menu
/// bar (an icon that opens a menu or panel) run as "accessory" apps, which the picker used to
/// leave out. Loupe lists them, except Apple's own helpers and helpers tucked inside another
/// app. It doesn't ask whether the icon is showing: macOS hides icons that don't fit in a
/// crowded menu bar, and a hidden icon's app is still one someone may be building.
enum MenuBarAppFilter {
    static func isCandidate(bundleIdentifier: String?, bundleURL: URL?) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty,
              // Apple's helpers (Passwords, Xcode's services and so on) can't be changed
              !bundleIdentifier.hasPrefix("com.apple."),
              let bundleURL, bundleURL.pathExtension == "app" else { return false }
        // A helper inside another app's bundle, such as an Electron app's helper
        return !bundleURL.deletingLastPathComponent().pathComponents.contains { $0.hasSuffix(".app") }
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
    /// pop-up menus 101). Ordinary and floating windows sit below.
    static let menuLayers = 20..<200

    /// Menu-bar-only apps have no ordinary windows, so any window they show is their dropdown.
    /// Tooltips (200) and anything above stay out either way.
    static let menuBarOnlyLayers = 0..<200

    /// The app's open menus and dropdowns, or nil when it has none
    static func surface(in windows: [WindowInfo], pid: pid_t, isMenuBarOnly: Bool) -> MenuSurface? {
        let layers = isMenuBarOnly ? menuBarOnlyLayers : menuLayers
        let open = windows.filter {
            $0.pid == pid && layers.contains($0.layer) && $0.alpha > 0
                && $0.bounds.width > 1 && $0.bounds.height > 1
        }
        guard let first = open.first else { return nil }
        let frame = open.dropFirst().reduce(first.bounds) { $0.union($1.bounds) }
        return MenuSurface(frame: frame, layer: open.map(\.layer).max() ?? first.layer)
    }

    /// The app's open menus and dropdowns right now
    static func current(pid: pid_t, isMenuBarOnly: Bool) -> MenuSurface? {
        surface(in: onScreenWindows(), pid: pid, isMenuBarOnly: isMenuBarOnly)
    }

    /// Every on-screen window, from the window server
    static func onScreenWindows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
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
    /// Whether a note is on something inside a menu or dropdown: a menu item, or anything in
    /// a menu-bar-only app (which has nothing outside its menus and panels).
    static func isInDropdown(_ note: Annotation, appIsMenuBarOnly: Bool) -> Bool {
        appIsMenuBarOnly || !NoteLocator.isTrackable(note)
    }

    /// The name of the menu bar item a note's menu hangs from, if the note is in a menu
    static func menuBarItemName(for note: Annotation) -> String? {
        guard let item = note.hierarchyPath.last(where: { $0.role == "AXMenuBarItem" }) else { return nil }
        return [item.title, item.description].compactMap { $0 }.first { !$0.isEmpty }
    }

    /// How many notes to show on each icon, by the icon's position in `icons`
    /// - Parameters:
    ///   - notes: The app's notes that are inside its menus and dropdowns
    ///   - icons: The app's menu bar icons, in the order the menu bar reports them
    /// - Returns: Counts by icon index. Notes from a menu bar item that isn't one of the icons
    ///   (an app's own File or Edit menu) aren't counted. A menu-bar-only app's panel notes,
    ///   which don't name an icon, go on its first icon.
    static func counts(for notes: [Annotation], icons: [MenuBarItemIcon], appIsMenuBarOnly: Bool) -> [Int: (open: Int, total: Int)] {
        guard !icons.isEmpty else { return [:] }
        var counts: [Int: (open: Int, total: Int)] = [:]
        for note in notes {
            let index: Int?
            if let name = menuBarItemName(for: note) {
                index = icons.firstIndex { $0.name == name } ?? (appIsMenuBarOnly ? 0 : nil)
            } else {
                index = appIsMenuBarOnly ? 0 : nil
            }
            guard let index else { continue }
            var count = counts[index] ?? (0, 0)
            count.total += 1
            if note.status.isOpen { count.open += 1 }
            counts[index] = count
        }
        return counts
    }

    /// The app's menu bar icons right now. Reads only.
    static func icons(of app: AXUIElement) -> [MenuBarItemIcon] {
        guard let extras = AXRead.element(app, "AXExtrasMenuBar") else { return [] }
        return AXRead.children(of: extras).compactMap { item in
            guard let frame = AXRead.frame(item), !frame.isEmpty else { return nil }
            let name = [AXRead.string(item, kAXTitleAttribute), AXRead.string(item, kAXDescriptionAttribute)]
                .compactMap { $0 }.first { !$0.isEmpty }
            return MenuBarItemIcon(name: name, frame: frame)
        }
    }
}
