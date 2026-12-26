import Testing
import AppKit
@testable import LoupeFeature

/// Menu bar apps: which ones join the app list, how Loupe spots an open menu, and where
/// notes inside a closed menu are counted
struct MenuBarAppTests {

    // MARK: Which menu-bar-only apps are listed

    @Test func thirdPartyMenuBarAppsAreCandidatesButAppleHelpersAreNot() {
        func app(_ path: String) -> URL { URL(fileURLWithPath: path) }
        #expect(MenuBarAppFilter.isCandidate(bundleIdentifier: "pl.maketheweb.cleanshotx", bundleURL: app("/Applications/CleanShot X.app")))
        // A developer's own build, wherever it was built
        #expect(MenuBarAppFilter.isCandidate(bundleIdentifier: "dev.example.WeatherBar", bundleURL: app("/Users/me/Library/Developer/Xcode/DerivedData/WeatherBar/Build/Products/Debug/WeatherBar.app")))
        #expect(!MenuBarAppFilter.isCandidate(bundleIdentifier: "com.apple.Passwords.MenuBarExtra", bundleURL: app("/System/Applications/Passwords.app/Contents/Library/LoginItems/PasswordsMenuBarExtra.app")))
        // Helpers in another app's Frameworks folder aren't apps anyone picks
        #expect(!MenuBarAppFilter.isCandidate(bundleIdentifier: "com.example.chat.helper", bundleURL: app("/Applications/Chat.app/Contents/Frameworks/Chat Helper.app")))
        // A menu bar app can run its icon from a login item inside its own bundle
        #expect(MenuBarAppFilter.isCandidate(bundleIdentifier: "dev.example.WeatherBar.helper", bundleURL: app("/Applications/WeatherBar.app/Contents/Library/LoginItems/WeatherBar Helper.app")))
        #expect(!MenuBarAppFilter.isCandidate(bundleIdentifier: "dev.example.agent", bundleURL: app("/usr/local/bin/agent")))
        #expect(!MenuBarAppFilter.isCandidate(bundleIdentifier: nil, bundleURL: app("/Applications/Thing.app")))
        #expect(!MenuBarAppFilter.isCandidate(bundleIdentifier: "", bundleURL: app("/Applications/Thing.app")))
    }

    @Test func menuBarOnlyComesFromTheAppNotHavingADockIcon() {
        #expect(!TargetApp(id: 1, name: "Notes").isMenuBarOnly)
        #expect(TargetApp(id: 2, name: "WeatherBar", isMenuBarOnly: true).isMenuBarOnly)
    }

    // MARK: Spotting an open menu

    private let pid: pid_t = 42
    private func window(_ layer: Int, _ bounds: CGRect, pid: pid_t? = nil, alpha: Double = 1) -> MenuSurfaceFinder.WindowInfo {
        MenuSurfaceFinder.WindowInfo(pid: pid ?? self.pid, layer: layer, bounds: bounds, alpha: alpha)
    }

    @Test func anOrdinaryWindowIsNotAMenu() {
        let windows = [window(0, CGRect(x: 100, y: 100, width: 800, height: 600))]
        #expect(MenuSurfaceFinder.surface(in: windows, pid: pid, isMenuBarOnly: false, menuBarStrips: strips) == nil)
    }

    @Test func aPopUpMenuIsFound() {
        let menu = CGRect(x: 1763, y: -41, width: 291, height: 243)
        let windows = [window(0, CGRect(x: 0, y: 0, width: 800, height: 600)), window(101, menu)]
        #expect(MenuSurfaceFinder.surface(in: windows, pid: pid, isMenuBarOnly: false, menuBarStrips: strips) == MenuSurface(frame: menu, layer: 101))
    }

    @Test func aMenuAndItsSubmenuAreCoveredTogether() {
        let menu = CGRect(x: 100, y: 30, width: 200, height: 300)
        let submenu = CGRect(x: 300, y: 120, width: 180, height: 200)
        let surface = MenuSurfaceFinder.surface(in: [window(101, menu), window(101, submenu)], pid: pid, isMenuBarOnly: false, menuBarStrips: strips)
        #expect(surface?.frame == menu.union(submenu))
    }

    @Test func otherAppsMenusTooltipsAndHiddenWindowsDontCount() {
        let windows = [
            window(101, CGRect(x: 0, y: 0, width: 200, height: 200), pid: 7),
            window(200, CGRect(x: 0, y: 0, width: 120, height: 20)),
            window(101, CGRect(x: 0, y: 0, width: 200, height: 200), alpha: 0),
            window(101, CGRect(x: 0, y: 0, width: 1, height: 1))
        ]
        #expect(MenuSurfaceFinder.surface(in: windows, pid: pid, isMenuBarOnly: false, menuBarStrips: strips) == nil)
    }

    /// The menu bar of a 1470-point-wide display, 33 points tall
    private let strips = [CGRect(x: 0, y: 0, width: 1470, height: 33)]

    @Test func aMenuBarAppsPanelHangingFromTheMenuBarIsItsDropdown() {
        // A menu bar panel can open at any level, just below the menu bar
        let panel = CGRect(x: 1100, y: 30, width: 260, height: 180)
        #expect(MenuSurfaceFinder.surface(in: [window(0, panel)], pid: pid, isMenuBarOnly: true, menuBarStrips: strips) == MenuSurface(frame: panel, layer: 0))
        #expect(MenuSurfaceFinder.surface(in: [window(0, panel)], pid: pid, isMenuBarOnly: false, menuBarStrips: strips) == nil)
    }

    @Test func aMenuBarAppsSettingsWindowIsNotADropdown() {
        // Out on the screen, not hanging from the menu bar: Space stays with whoever is typing
        let settings = CGRect(x: 400, y: 300, width: 500, height: 400)
        #expect(MenuSurfaceFinder.surface(in: [window(0, settings)], pid: pid, isMenuBarOnly: true, menuBarStrips: strips) == nil)
    }

    @Test func aMenuBarIconDrawnAsAWindowIsNotAnOpenMenu() {
        // Some macOS versions draw each menu bar icon as a window of its app, at the status bar's level
        let icon = CGRect(x: 1100, y: 0, width: 33, height: 33)
        #expect(MenuSurfaceFinder.surface(in: [window(25, icon)], pid: pid, isMenuBarOnly: false, menuBarStrips: strips) == nil)
        #expect(MenuSurfaceFinder.surface(in: [window(25, icon)], pid: pid, isMenuBarOnly: true, menuBarStrips: strips) == nil)
        // Its menu, open below it, still counts (the window server includes the shadow above)
        let menu = CGRect(x: 1030, y: -41, width: 291, height: 243)
        #expect(MenuSurfaceFinder.surface(in: [window(25, icon), window(101, menu)], pid: pid, isMenuBarOnly: false, menuBarStrips: strips)?.frame == menu)
    }

    // MARK: Notes inside menus

    private func menuPath(_ menuBarItem: String) -> [HierarchyNode] {
        [
            HierarchyNode(role: "AXApplication"),
            HierarchyNode(role: "AXMenuBar"),
            HierarchyNode(role: "AXMenuBarItem", title: menuBarItem),
            HierarchyNode(role: "AXMenu"),
            HierarchyNode(role: "AXMenuItem", title: "Refresh Now")
        ]
    }

    private func note(role: String, path: [HierarchyNode] = [], window: CGRect? = nil, status: NoteStatus = .pending) -> Annotation {
        Annotation(
            badgeNumber: 1,
            text: "Rename",
            elementFrame: CGRect(x: 10, y: 40, width: 140, height: 24),
            elementRole: role,
            elementIdentifier: nil,
            hierarchyPath: path,
            windowFrame: window,
            status: status
        )
    }

    @Test func menuItemsAreInsideDropdownsAndWindowElementsAreNot() {
        #expect(MenuBarNoteGrouping.isInDropdown(note(role: "AXMenuItem", path: menuPath("List")), appIsMenuBarOnly: false, menuBarStrips: strips))
        #expect(!MenuBarNoteGrouping.isInDropdown(note(role: "AXButton"), appIsMenuBarOnly: false, menuBarStrips: strips))
        // In a menu bar app's panel, which hangs from the menu bar
        #expect(MenuBarNoteGrouping.isInDropdown(note(role: "AXButton", window: CGRect(x: 1100, y: 30, width: 260, height: 180)), appIsMenuBarOnly: true, menuBarStrips: strips))
        // In the same app's Settings window, out on the screen
        #expect(!MenuBarNoteGrouping.isInDropdown(note(role: "AXButton", window: CGRect(x: 400, y: 300, width: 500, height: 400)), appIsMenuBarOnly: true, menuBarStrips: strips))
    }

    @Test func aMenuNoteRemembersItsMenuBarItem() {
        #expect(MenuBarNoteGrouping.menuBarItemName(for: note(role: "AXMenuItem", path: menuPath("Grid View"))) == "Grid View")
        #expect(MenuBarNoteGrouping.menuBarItemName(for: note(role: "AXButton")) == nil)
    }

    @Test func notesAreCountedOnTheIconTheirMenuOpensFrom() {
        let icons = [
            MenuBarItemIcon(name: "List", frame: CGRect(x: 1842, y: 3, width: 35, height: 25)),
            MenuBarItemIcon(name: "Grid View", frame: CGRect(x: 1811, y: 3, width: 33, height: 25))
        ]
        let notes = [
            note(role: "AXMenuItem", path: menuPath("Grid View")),
            note(role: "AXMenuItem", path: menuPath("Grid View"), status: .done),
            note(role: "AXMenuItem", path: menuPath("List"), status: .done),
            // A panel note names no icon, so it goes on the first
            note(role: "AXButton")
        ]
        let counts = MenuBarNoteGrouping.counts(for: notes, icons: icons, appIsMenuBarOnly: true)
        #expect(counts[1]?.open == 1)
        #expect(counts[1]?.total == 2)
        #expect(counts[0]?.open == 1)
        #expect(counts[0]?.total == 2)
    }

    @Test func anAppsOwnFileMenuIsNotCountedOnAMenuBarIcon() {
        let icons = [MenuBarItemIcon(name: "List", frame: CGRect(x: 1842, y: 3, width: 35, height: 25))]
        let counts = MenuBarNoteGrouping.counts(for: [note(role: "AXMenuItem", path: menuPath("File"))], icons: icons, appIsMenuBarOnly: false)
        #expect(counts.isEmpty)
        #expect(MenuBarNoteGrouping.counts(for: [note(role: "AXMenuItem", path: menuPath("List"))], icons: [], appIsMenuBarOnly: true).isEmpty)
    }

    // MARK: Names macOS reports for menu items

    @Test func actionNamesAreNotTreatedAsIdentifiers() {
        // SwiftUI gives every menu item this one; AppKit reports the item's action
        for name in ["menuAction:", "terminate:", "orderFrontStandardAboutPanel:", "performClose:", "tableView:didClick:"] {
            #expect(ElementFingerprint.isActionName(name), "\(name)")
            #expect(ElementFingerprint.developerIdentifier(name) == nil, "\(name)")
            #expect(ElementFingerprint.stableIdentifier(name) == nil, "\(name)")
        }
        // Identifiers developers set are kept
        for name in ["refreshNow", "save-button", "settings.general", "First Text View", "Time: 10:30"] {
            #expect(!ElementFingerprint.isActionName(name), "\(name)")
            #expect(ElementFingerprint.developerIdentifier(name) == name, "\(name)")
        }
        #expect(ElementFingerprint.developerIdentifier(nil) == nil)
    }

    @Test func aMenuItemWithoutAnIdentifierIsNamedByItsTitle() {
        let label = ElementKind.technicalLabel(
            role: "AXMenuItem",
            identifier: ElementFingerprint.developerIdentifier("menuAction:"),
            title: "Refresh Now"
        )
        #expect(label == "AXMenuItem[title=\"Refresh Now\"]")
        let patterns = SearchPatternGenerator.patterns(identifier: ElementFingerprint.developerIdentifier("menuAction:"), title: "Refresh Now", role: "AXMenuItem")
        #expect(!patterns.contains { $0.contains("menuAction") })
        #expect(patterns.contains { $0.contains("Refresh Now") })
    }

    // MARK: What people see

    @MainActor
    @Test func theShortcutsAreWrittenTheSameEverywhere() {
        #expect(GlobalHotKey.Key.noteInMenu.displayText == "Space")
        #expect(GlobalHotKey.Key.toggleInspection.displayText == "⌃⌘L")
        #expect(OverlayWindowController.menuNoteHint == "Press the spacebar to add a note")
        // In a menu a click would choose the item, so a badge's note opens with the spacebar
        #expect(OverlayWindowController.menuOpenHint == "Press the spacebar to open.")
        #expect(OverlayWindowController.clickToOpenHint == "Click to open.")
        #expect(ShortcutSettingsSection.explanation.contains("⌃⌘L works from any app"))
        #expect(ShortcutSettingsSection.explanation.contains("press the spacebar"))
        // Copy people read never uses em dashes
        for text in [
            ShortcutSettingsSection.explanation, OverlayWindowController.menuNoteHint,
            OverlayWindowController.unfinishedNoteHint, OverlayWindowController.menuOpenHint
        ] {
            #expect(!text.contains("\u{2014}"))
        }
    }

    @Test func escapeStopsInspectingOnlyInTheInspectedAppOrLoupe() {
        func holds(inspecting: Bool = true, note: Bool = false, menu: Bool = false, front: pid_t? = 10, loupeBusy: Bool = false) -> Bool {
            OverlayWindowController.holdsEscape(
                isInspecting: inspecting, isNoteOpen: note, isMenuOpen: menu,
                frontmostPID: front, inspectedPID: 10, loupePID: 20, isLoupeBusy: loupeBusy
            )
        }
        #expect(holds())                       // in the inspected app
        #expect(holds(front: 20))              // in Loupe, right after opening its toolbar
        #expect(!holds(front: 30))             // another app keeps its Escape
        #expect(!holds(menu: true))            // Escape closes the open menu
        #expect(!holds(note: true))            // Escape closes the note window
        #expect(!holds(inspecting: false))
        #expect(!holds(front: nil))
        // Loupe's own app picker, Settings popover or right-click menu closes with Escape
        #expect(!holds(front: 20, loupeBusy: true))
        #expect(holds(front: 10, loupeBusy: true))
        #expect(GlobalHotKey.Key.stopInspecting.displayText == "Esc")
    }

    @MainActor
    @Test func eachShortcutGetsItsOwnHotKey() {
        let toggle = GlobalHotKey(.toggleInspection)
        let note = GlobalHotKey(.noteInMenu)
        #expect(!toggle.isRegistered)
        #expect(!note.isRegistered)
        note.unregister() // Letting go of a key Loupe doesn't hold is harmless
        #expect(!note.isRegistered)
    }

    @Test func aMenuItemsLabelSitsBesideItNotOverTheItemsBelow() {
        // A 1470 x 956 display with a 33-point menu bar, in AppKit coordinates
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 923)
        let size = NSSize(width: 180, height: 36)
        // A menu item near the right of the screen: the label goes on its left, lined up with it
        let item = CGRect(x: 1270, y: 860, width: 140, height: 24)
        let origin = ElementLabelWindowController.originBeside(item, size: size, visibleFrame: screen)
        #expect(origin.x + size.width <= item.minX)
        #expect(abs((origin.y + size.height / 2) - item.midY) < 0.5)
        // Near the left edge there's no room on the left, so it goes on the right
        let leftItem = CGRect(x: 20, y: 400, width: 140, height: 24)
        #expect(ElementLabelWindowController.originBeside(leftItem, size: size, visibleFrame: screen).x >= leftItem.maxX)
        // No room on either side: it stays on screen
        let wideItem = CGRect(x: 100, y: 400, width: 1300, height: 24)
        let wideOrigin = ElementLabelWindowController.originBeside(wideItem, size: size, visibleFrame: screen)
        #expect(wideOrigin.x + size.width <= screen.maxX - 4)
    }

    @Test func theMenuBarCountSitsOnTheIconsTopRightCorner() throws {
        let screens = [CGRect(x: 0, y: 0, width: 1470, height: 956)]
        let icon = CGRect(x: 1011, y: 3, width: 33, height: 25)
        let frame = try #require(MenuBarNoteBadgesController.screenFrame(forBadgeOn: icon, width: 16, primaryHeight: 956, screenFrames: screens))
        #expect(frame.midX == icon.maxX - 4)
        // Its top lines up with the icon's top (AppKit measures from the bottom of the screen)
        #expect(frame.maxY == 956 - icon.minY)
    }

    @Test func noCountWhileTheMenuBarIsHidden() {
        // A full-screen app hides the menu bar, and its icons report frames above the screen
        let screens = [CGRect(x: 0, y: 0, width: 1470, height: 956)]
        let hidden = CGRect(x: 1011, y: -30, width: 33, height: 25)
        #expect(MenuBarNoteBadgesController.screenFrame(forBadgeOn: hidden, width: 16, primaryHeight: 956, screenFrames: screens) == nil)
    }
}
