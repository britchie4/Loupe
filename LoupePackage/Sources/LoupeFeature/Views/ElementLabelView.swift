import SwiftUI
import AppKit

extension View {
    /// System Liquid Glass on macOS 26+, so the label follows the user's transparency setting;
    /// the lighter custom effect on earlier versions
    @ViewBuilder
    func loupeLabelGlassBackground(cornerRadius: CGFloat) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(LightLiquidGlassBackground(cornerRadius: cornerRadius))
        }
    }
}

/// Small floating label showing the current element's role and title
public struct ElementLabelView: View {
    let role: String
    let title: String?
    let description: String?
    let identifier: String?
    let value: String?
    /// The words inside a list row
    let textInside: [String]
    let namingStyle: NamingStyle
    /// A second line saying how to make a note here, when a plain click isn't all there is
    let hint: String?

    public init(role: String, title: String?, description: String? = nil, identifier: String?, value: String? = nil, textInside: [String] = [], namingStyle: NamingStyle = .humanized, hint: String? = nil) {
        self.role = role
        self.title = title
        self.description = description
        self.identifier = identifier
        self.value = value
        self.textInside = textInside
        self.namingStyle = namingStyle
        self.hint = hint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                switch namingStyle {
                case .humanized:
                    humanizedLabel
                case .technical:
                    technicalLabel
                }
            }
            if let hint {
                LabelHint(text: hint)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .loupeLabelGlassBackground(cornerRadius: 6)
    }

    /// Humanized label, the same plain names as the note window: `Menu "Regular"`
    private var humanizedLabel: some View {
        HStack(spacing: 4) {
            Text(ElementKind.name(forRole: role))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)

            if let displayText = ElementKind.visibleText(
                title: title, description: description, value: value, textInside: textInside, identifier: identifier
            ) {
                Text("\u{201C}\(displayText)\u{201D}")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(.primary)
                    .lineLimit(1)
            }
        }
    }

    /// Technical label: `AXButton[title="Save"]`
    private var technicalLabel: some View {
        Text(technicalString)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(.primary)
            .lineLimit(1)
    }

    /// Build technical string like `AXButton[title="Save"]`
    private var technicalString: String {
        ElementKind.technicalLabel(role: role, identifier: identifier, title: title, description: description)
    }
}

/// The label's smaller second line
private struct LabelHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(.secondary)
            .lineLimit(1)
    }
}

/// The label while several elements are being picked: "3 buttons"
private struct PickLabelView: View {
    let text: String
    let hint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)
            if let hint {
                LabelHint(text: hint)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .loupeLabelGlassBackground(cornerRadius: 6)
    }
}

// MARK: - Light Liquid Glass Background

/// Lighter liquid glass effect for small UI elements like hover labels
/// Uses inner glow and multi-layer shadows but skips the border stroke for subtlety
private struct LightLiquidGlassBackground: View {
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        ZStack {
            // Material backdrop
            shape
                .fill(.ultraThinMaterial)

            // Subtle inner glow
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.12),
                            Color.clear
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
        }
        // Multi-layer shadows (lighter than full effect)
        .shadow(color: .black.opacity(0.12), radius: 8, x: 0, y: 4)   // Ambient
        .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)   // Near
    }
}

// MARK: - Element Label Window Controller

/// Controller for the floating element label window
@MainActor
public final class ElementLabelWindowController {

    private var window: NSWindow?
    private var hostingView: NSHostingView<ElementLabelView>?

    /// The label's window level, one above the overlay's (which rises above any open menu)
    var level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1) {
        didSet { window?.level = level }
    }

    public init() {}

    /// Show the label near an element frame
    /// - Parameters:
    ///   - element: The accessibility element info
    ///   - highlightFrame: The element's frame in screen coordinates (AppKit coordinate system)
    ///   - namingStyle: The naming style to use for display
    ///   - hint: A second line saying how to add a note, where clicking won't
    public func show(for element: AXElementInfo, highlightFrame: CGRect, namingStyle: NamingStyle = .humanized, hint: String? = nil) {
        let label = ElementLabelView(
            role: element.role,
            title: element.title,
            description: element.axDescription,
            identifier: element.identifier,
            value: element.value,
            textInside: element.textInside,
            namingStyle: namingStyle,
            hint: hint
        )
        present(label) { size in
            // A label above or below a menu item would cover the items next to it
            element.role == "AXMenuItem"
                ? Self.originBeside(highlightFrame, size: size)
                : self.origin(above: highlightFrame, size: size)
        }
    }

    /// Say what's picked, above an element
    /// - Parameter frame: The element's frame in screen coordinates (AppKit coordinate system)
    func show(_ text: String, hint: String?, above frame: CGRect) {
        present(PickLabelView(text: text, hint: hint)) { self.origin(above: frame, size: $0) }
    }

    /// Say what's picked, below and to the right of the pointer
    /// - Parameter pointer: In screen coordinates (AppKit coordinate system)
    func show(_ text: String, hint: String?, beside pointer: NSPoint) {
        present(PickLabelView(text: text, hint: hint)) { size in
            Self.origin(beside: pointer, size: size, visibleFrame: (NSScreen.screen(containing: pointer) ?? NSScreen.primaryScreen)?.visibleFrame)
        }
    }

    private func present(_ label: some View, at origin: (NSSize) -> NSPoint) {
        if window == nil {
            createWindow()
        }

        guard let window = window else { return }

        // Update content
        let hosting = NSHostingView(rootView: label)
        hosting.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        window.contentView = hosting

        // Size to fit content
        let fittingSize = hosting.fittingSize
        let labelSize = NSSize(
            width: min(fittingSize.width + 4, 300),
            height: fittingSize.height + 4
        )

        window.setFrame(NSRect(origin: origin(labelSize), size: labelSize), display: true)
        window.orderFront(nil)
    }

    /// Above the highlight, centered horizontally, and on screen
    private func origin(above frame: CGRect, size: NSSize) -> NSPoint {
        adjustOriginToScreen(NSPoint(x: frame.midX - size.width / 2, y: frame.maxY + 8), size: size)
    }

    /// Below and to the right of the pointer, or on its other side where the screen ends
    nonisolated static func origin(beside pointer: NSPoint, size: NSSize, visibleFrame visible: CGRect?) -> NSPoint {
        var origin = NSPoint(x: pointer.x + 18, y: pointer.y - 20 - size.height)
        guard let visible else { return origin }
        if origin.x + size.width > visible.maxX - 4 { origin.x = pointer.x - 12 - size.width }
        if origin.y < visible.minY + 4 { origin.y = pointer.y + 12 }
        return origin
    }

    /// Hide the label
    public func hide() {
        window?.orderOut(nil)
    }

    /// Update position without recreating content
    public func updatePosition(highlightFrame: CGRect) {
        guard let window = window, window.isVisible else { return }

        let labelSize = window.frame.size
        let labelOrigin = NSPoint(
            x: highlightFrame.midX - labelSize.width / 2,
            y: highlightFrame.maxY + 8
        )

        let adjustedOrigin = adjustOriginToScreen(labelOrigin, size: labelSize)
        window.setFrameOrigin(adjustedOrigin)
    }

    // MARK: - Private

    private func createWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 24),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = level
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        self.window = window
    }

    /// Beside an element, lined up with it: on the left, or on the right when the left side is
    /// off screen. Menus open near the right of the screen, so the left usually has room.
    /// - Parameter elementFrame: In AppKit screen coordinates (bottom-left origin)
    static func originBeside(_ elementFrame: CGRect, size: NSSize) -> NSPoint {
        originBeside(
            elementFrame,
            size: size,
            visibleFrame: (NSScreen.screen(containing: elementFrame) ?? NSScreen.primaryScreen)?.visibleFrame
        )
    }

    /// - Parameter visibleFrame: The usable part of the element's screen, if known
    nonisolated static func originBeside(_ elementFrame: CGRect, size: NSSize, visibleFrame visible: CGRect?) -> NSPoint {
        let gap: CGFloat = 10
        var x = elementFrame.minX - gap - size.width
        if let visible, x < visible.minX + 4 {
            x = elementFrame.maxX + gap
        }
        var y = elementFrame.midY - size.height / 2
        if let visible {
            // Neither side has room (a very wide menu): stay on screen, even over the menu
            x = min(max(x, visible.minX + 4), visible.maxX - size.width - 4)
            y = min(max(y, visible.minY + 4), visible.maxY - size.height - 4)
        }
        return NSPoint(x: x, y: y)
    }

    private func adjustOriginToScreen(_ origin: NSPoint, size: NSSize) -> NSPoint {
        guard let screen = NSScreen.screen(containing: origin) ?? NSScreen.primaryScreen else { return origin }

        let screenFrame = screen.visibleFrame
        var adjusted = origin

        // Keep within horizontal bounds
        if adjusted.x < screenFrame.minX {
            adjusted.x = screenFrame.minX + 4
        } else if adjusted.x + size.width > screenFrame.maxX {
            adjusted.x = screenFrame.maxX - size.width - 4
        }

        // Keep within vertical bounds
        if adjusted.y + size.height > screenFrame.maxY {
            // Place below the element if it would go off top
            adjusted.y = origin.y - size.height - 16 - 8
        }
        if adjusted.y < screenFrame.minY {
            adjusted.y = screenFrame.minY + 4
        }

        return adjusted
    }
}
