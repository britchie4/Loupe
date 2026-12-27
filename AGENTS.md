# Loupe Project Instructions

These instructions apply to any coding agent (Claude, Codex, or others). `CLAUDE.md` only imports this file; edit this file, not that one.

## Product purpose

Loupe is a native macOS accessibility utility for inspecting and annotating interface elements. Changes must remain dependable in the real app, where macOS Accessibility permission, overlay behavior, signing, and coordinate conversion all affect what the user experiences.

## Project boundaries

- Open and build `Loupe.xcworkspace`; do not substitute the `.xcodeproj`.
- Keep the app shell in `Loupe/` and feature implementation in `LoupePackage/Sources/LoupeFeature/` consistent with the existing workspace and Swift package boundary.
- Types consumed by the app target must remain accessible across that package boundary (mark them `public`, with a `public init()`).
- Accessibility coordinates use a top-left origin while AppKit screen coordinates use a bottom-left origin. Preserve and verify the existing conversion whenever selection, positioning, or overlays are involved.
- Package dependencies belong in `LoupePackage/Package.swift`; build settings belong in the XCConfig files in `Config/` (Shared, Debug, Release, Tests) unless the established project structure requires otherwise.

## Working agreements

- Inspect Git status before working. Preserve unrelated changes and untracked build output; do not clean, delete, pull, or rewrite repository state unless asked.
- Treat signing, entitlements, App Sandbox, Accessibility permission, window level, and overlay event handling as sensitive boundaries. Inspect their current behavior before changing them, and do not broaden permissions merely to make a test pass.
- Keep the experience native and accessible. Avoid changes that interfere with other apps, trap input, or leave overlays active unexpectedly.
- Do not confuse a successful build with successful accessibility behavior. Permission prompts, first-run state, multi-display coordinates, and the actual overlay must be checked when relevant.
- Do not turn conversational promises into standing instructions or memory automatically. Propose additions to this file and make them only when the user approves.

## Verification and handoff

Choose verification for the affected behavior. Documentation-only changes do not require a build or launch. Changes to selection, overlays, coordinates, permissions, or interaction require relevant real-app checks as well as appropriate automated checks.

- Build: `xcodebuild -workspace Loupe.xcworkspace -scheme Loupe -configuration Debug build`
- Test (unit + UI): `xcodebuild -workspace Loupe.xcworkspace -scheme Loupe -configuration Debug test`
- Package unit tests only: `swift test --package-path LoupePackage`
- UI tests only: `xcodebuild -workspace Loupe.xcworkspace -scheme Loupe -only-testing:LoupeUITests test`
  - macOS can ask for Brent's password before it lets UI tests run, even a day after they passed. Until someone enters it, the run (this one or the full test above) ends with "Timed out while enabling automation mode". That isn't a failing test. Run them while Brent is at the Mac, and never enter the password yourself.
- Clean build (only when asked, per the working agreements): `xcodebuild -workspace Loupe.xcworkspace -scheme Loupe clean`
- For visible or interaction changes, verify the running app with the relevant Accessibility permission state and on the affected display arrangement.
- Report user impact, checks performed, permission or signing assumptions, and anything that still requires a real-device or packaged-app check.
- Releasing a new version: follow `.agents/skills/release-loupe/SKILL.md`. It builds, signs and notarizes privately, then stops for Brent's go-ahead before anything public (the GitHub release and the update feed).

## macOS behavior that has caught us

Found while shipping 2.2.0 and adding menu bar apps (December 2026). Check these before changing notifications, activation, views that can be empty, menus, menu bar apps, the note window's size, or keyboard shortcuts.

- **Notification permission is asked once, in words Loupe can't change.** macOS writes the prompt, and on current versions it appears as a notification. Clicking its body opens Loupe without granting permission, and after any "no" macOS never asks again; only System Settings can undo it. So Loupe explains in its own words before asking (the setup card and Settings, through `NotificationPermission`), and offers Open Settings, which opens `x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=<bundle id>`. To see what macOS decided, run `/usr/bin/log show --predicate 'subsystem == "com.apple.UserNotifications"'` and look for `Requested authorization [ didGrant: ...` (write `/usr/bin/log`: zsh's own `log` command hides it). Debug builds accept `-LoupeNotificationPreview notAsked|allowed|blocked` to show each state without touching System Settings.
- **A SwiftUI view that shows nothing never starts its work.** When a view's body comes out empty (for example a `switch` whose case is `EmptyView()`), its `.task` and `.onReceive` never run. Settings' Allow line stayed hidden this way, because its check with macOS never ran. Attach refresh work to something that's always on screen.
- **macOS can quietly refuse to bring another app forward.** Since macOS 14, `NSRunningApplication.activate` from Loupe can be declined without an error, for example right after a notification click while Loupe is still becoming active. The note then floated beside an app hidden behind other windows. Use `AccessibilityInspector.bringAppToFront(pid:)` (it sets the app's frontmost attribute, as clicking its Dock icon would), keep asking until `NSWorkspace.shared.frontmostApplication` is that app, and only then place UI on it. To verify, check the window stacking order: Loupe's note window takes the keyboard afterwards, so the frontmost app reads as Loupe either way. Debug builds accept `-LoupeOpenNote <note id>` to open a note the way a notification click does.
- **Menus aren't windows to the Accessibility API, but the window server lists them.** An open menu, dropdown or submenu never appears in an app's `AXWindows`, so the overlay, which follows the app's window, can't reach it. The window server lists it as one of the app's windows at a level above ordinary windows (pop-up menus are 101). `MenuSurfaceFinder` finds open menus that way, and the overlay then sits one level above and lets clicks through. Hit-testing (`AXUIElementCopyElementAtPosition`) works normally inside an open menu.
- **macOS hides menu bar icons that don't fit, and a hidden icon's app reports none.** On a crowded menu bar (common on MacBooks with a notch) extra icons move behind Show Hidden Menu Bar Items. While hidden, the app's `AXExtrasMenuBar` disappears entirely, so don't decide whether an app is a menu bar app by asking for its icons: `MenuBarAppFilter` goes by activation policy (`.accessory`) and bundle instead. Status item icons are also drawn by the system, not the app's own windows, so the app's window list never includes them.
- **SwiftUI's popover-style menu bar panel only opens on a real click.** `MenuBarExtra` with `.menuBarExtraStyle(.window)` ignores an accessibility press (`AXPress` reports success and nothing opens); the `.menu` style opens with one. To test the panel style, someone has to click its icon. A small LSUIElement test app built with `swiftc -parse-as-library` and ad-hoc signed is enough to reproduce menu bar behavior.
- **Hot keys reach Loupe while another app's menu is open, and the menu never sees the key.** `RegisterEventHotKey` shortcuts (`GlobalHotKey`) are delivered even during another app's menu tracking, and the key press is consumed, so the menu stays open. That's why Space can add a note inside a menu. A hot key without modifiers takes that key from every app, so Loupe holds Space only while the inspected app has a menu open and no note window is, and lets it go at once. Escape is held the same way: while inspecting, only when the inspected app or Loupe is in front, and never while a menu or note window is open (each closes with Escape itself). Loupe needs it because inspecting hands the keyboard to the inspected app, so the overlay never hears Escape otherwise. Shortcuts held the whole time Loupe runs (⌃⌘L) must avoid common app shortcuts: ⌥⌘L is Downloads in Finder and Safari, and ⇧⌘L is Xcode's Library.
- **Taking the keyboard closes another app's menu, and a menu takes a moment to show.** If a Loupe window takes the keyboard while the inspected app has a menu open, macOS closes the menu. The menu's window appears a little after the click (80 to 280 ms was measured, longer in slow apps), so "no menu yet" doesn't mean none is coming. An app that is opening a menu can't answer an accessibility request until it's nearly done, so `NoteKeyboard` asks the app something, waits for the answer, and looks once more before taking the keyboard.
- **A menu can close after another app has already come to the front.** When someone clicks into another app while the inspected app has a menu open, the other app comes forward first and the menu closes a moment later. Loupe put its overlay back over the window whenever a menu closed, so it stayed there and took clicks meant for the app. Check which app is in front when a menu closes too (`isAnotherAppInFront` in `OverlayWindowController`), not only when an app comes forward. The same goes for a menu opened with a right-click while its app is in the background. To test it, open a menu in the inspected app, click into another app, and list the windows on screen: the overlay shouldn't be among them.
- **A drag doesn't always bring a background app to the front.** With simulated input on macOS 27, dragging across text in a background window selected it but left Loupe in front, so ⌘C went to Loupe. `NoteKeyboard` brings the app forward itself once text is selected. The first drag in a background app may only wake it.
- **Liquid Glass paints a soft shadow just outside its shape.** In a transparent window that fits the glass exactly, the window cuts that shadow off square, and macOS then traces the window's own shadow around the square corners. Clip the glass to its shape and round the window's content layer. Recomputing the window shadow doesn't help. The toolbar, the element label and the practice view use the same glass and weren't checked on light backgrounds.
- **When an app quits, macOS brings the next app forward before it says the app has quit.** That app takes the keyboard, and Loupe can take it for the person leaving. `TargetApp.hasQuit` asks the process itself, which shows it at once. If the app is reopened within thousandths of a second, several apps can come forward in a row, even the one that has just quit, with process ID -1.
- **An app takes the keyboard as it opens, before macOS says it has opened.** Loupe's note window still believes it has the keyboard until Loupe has handled losing it, and asking for it before then does nothing. So `NoteKeyboard` takes it back when the window says it lost it.
- **Loupe can freeze for a second if it brings itself forward through the Accessibility API just after an app quit.** Use `NSApp.activate(ignoringOtherApps: true)`. The plain `NSApp.activate()` is declined unless the person just clicked something of Loupe's, and `NSApp.isActive` reads true for a moment anyway.
- **macOS doesn't announce when a menu-bar-only app opens or quits.** No launch or quit notification arrives; only `NSWorkspace.shared.runningApplications` shows it. Observing that list tells Loupe at once, but macOS may already have forgotten which app quit (its process ID reads -1), so `AppCoordinator` checks whether the app it works with is still there instead. An app with a Dock icon is on the list before it has finished opening, so that one is left to macOS's own announcement.
- **A window that's resized after its content changed shows one wrong frame.** On macOS 27 windows draw at the very start of a turn of the run loop, so a resize that waits for the next turn comes too late: the note jumped, or was cut off, for a frame. Only `NSWindow.update()` runs before that, so the note window fits itself to its content there (`PopoverPanel.onUpdate`). It gets its new height at once and the note grows into it; when the note gets shorter, the window waits until that's done. A height that's measured and kept in a state arrives one layout late, so the element names use a `Layout` instead (`HeightOfContent`). Words that change while the note grows show up where they'll end, so `.geometryGroup()` keeps them with their row. None of this shows in a screenshot or a test of the final size: film the window frame by frame, and enlarge the frames.

## Architecture

Workspace + Swift package: `Loupe.xcodeproj` is a minimal app shell (`Loupe/LoupeApp.swift` is the entry point) that imports the `LoupeFeature` package, where all feature code lives.

`LoupePackage/Sources/LoupeFeature/` is organized by folder:
- `Models/`: value types such as `AXElementInfo` (extracted accessibility metadata: role, identifier, title, value, frame, hierarchy path, plus `searchPatterns` that help AI agents locate an element in code), annotations, selection regions, and settings.
- `Services/`: `AccessibilityInspector` (wraps the macOS Accessibility APIs: permission checks, app enumeration, element inspection at screen coordinates), app coordination and lifecycle, feedback output generation, and rich clipboard export.
- `Views/`: the inspection overlay (`OverlayWindowController`, a transparent borderless window floating above the target app that tracks position and draws highlight rectangles around hovered elements), floating toolbar, annotation popover and list, onboarding, and settings.
- `Theme/`: shared colors.

Coordinate conversion between the Accessibility API and AppKit lives in `OverlayWindowController` and `Views/NSScreen+CoordinateHelpers.swift`.

App Sandbox is currently disabled in `Config/Loupe.entitlements` to allow Accessibility API access.

## Reference docs

`docs/` holds the brand guidelines, release plan, past handoff notes, and demo assets.

## Platform

- macOS 14.0+ (Sonoma)
- Swift 6.1
- Swift Testing for unit tests, XCUITest for UI tests
