import AppKit
import Carbon.HIToolbox

/// Marks Loupe's hot keys among the app's Carbon events ("LOUP")
private let hotKeySignature: OSType = 0x4C_4F_55_50

/// A system-wide keyboard shortcut. Hot keys reach Loupe whichever app is in front, even while
/// another app's menu is open, and that app never sees the key press. So Loupe holds each one
/// only for as long as it needs it.
@MainActor
final class GlobalHotKey {
    /// A key and its modifiers, and how Loupe writes them
    struct Key: Sendable {
        let keyCode: UInt32
        let modifiers: UInt32
        /// How the shortcut is written in Loupe's interface
        let displayText: String
        /// Spoken form, for VoiceOver
        let accessibilityText: String

        /// ⌃⌘L: start or stop inspecting, from any app. Held the whole time Loupe runs, so it
        /// avoids ⌥⌘L (Downloads in Finder and Safari) and ⇧⌘L (Xcode's Library).
        static let toggleInspection = Key(
            keyCode: UInt32(kVK_ANSI_L),
            modifiers: UInt32(controlKey | cmdKey),
            displayText: "⌃⌘L",
            accessibilityText: "Control Command L"
        )

        /// Escape: stop inspecting. Held only while Loupe is inspecting and the inspected app (or
        /// Loupe) is in front, and let go for open menus and note windows, which close with
        /// Escape themselves. Without it, Escape went to the inspected app, which Loupe hands
        /// the keyboard to when inspecting starts.
        static let stopInspecting = Key(
            keyCode: UInt32(kVK_Escape),
            modifiers: 0,
            displayText: "Esc",
            accessibilityText: "Escape"
        )

        /// Space: add a note to the menu item under the pointer. In a menu a click chooses the
        /// item, so Loupe holds Space only while a menu is open under its highlight, and lets
        /// it go the moment the menu closes or a note window opens (so spaces type normally).
        static let noteInMenu = Key(
            keyCode: UInt32(kVK_Space),
            modifiers: 0,
            displayText: "Space",
            accessibilityText: "Space"
        )
    }

    let key: Key

    /// Called when the person presses the shortcut
    var onPress: (() -> Void)?

    /// Whether Loupe holds the shortcut right now
    var isRegistered: Bool { hotKey != nil }

    /// Also read when the hot key goes away, which can happen off the main actor
    private nonisolated(unsafe) var hotKey: EventHotKeyRef?
    private let id: UInt32

    init(_ key: Key) {
        self.key = key
        id = Self.nextID
        Self.nextID += 1
    }

    /// Start listening. Does nothing if Loupe already holds it; logs when another app has
    /// already taken the shortcut.
    func register() {
        guard hotKey == nil else { return }
        Self.installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            key.keyCode,
            key.modifiers,
            EventHotKeyID(signature: hotKeySignature, id: id),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            print("[Loupe] Couldn't take \(key.displayText) (status \(status)); another app may be using it")
            return
        }
        hotKey = ref
        Self.registry[id] = WeakHotKey(value: self)
    }

    /// A hot key nobody unregistered would keep its key from every app until Loupe quits
    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
    }

    /// Stop listening and give the shortcut back to other apps
    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        Self.registry[id] = nil
    }

    /// Hold the shortcut or let it go
    func setRegistered(_ registered: Bool) {
        if registered { register() } else { unregister() }
    }

    // MARK: Dispatch

    private struct WeakHotKey {
        weak var value: GlobalHotKey?
    }

    private static var nextID: UInt32 = 1
    /// Registered hot keys by id. One Carbon handler serves them all.
    private static var registry: [UInt32: WeakHotKey] = [:]
    private static var isHandlerInstalled = false

    private static func installHandlerIfNeeded() {
        guard !isHandlerInstalled else { return }
        isHandlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard hotKeyID.signature == hotKeySignature else { return OSStatus(eventNotHandledErr) }
            let id = hotKeyID.id
            // Carbon delivers hot keys on the main thread
            MainActor.assumeIsolated { GlobalHotKey.registry[id]?.value?.onPress?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
