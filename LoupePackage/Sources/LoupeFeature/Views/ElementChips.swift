import SwiftUI

/// The elements a group's note is about, by name. Pointing at one shows which it is in the app,
/// and while the note is being written each can be taken off.
struct ElementChips: View {
    let elements: [NoteElementSummary.Element]
    /// Elements Loupe can't find on screen right now
    let missingIDs: Set<UUID>
    /// nil for a saved note, whose elements stay as they are
    let onRemove: ((UUID) -> Void)?
    /// Called with the element the pointer is over, or nil when it leaves
    let onPointAt: (UUID?) -> Void

    @State private var pointedAtID: UUID?
    @State private var showsAll = false

    /// Enough to check a selection at a glance without pushing the text box down
    static let shownAtFirst = 8
    private static let maxHeight: CGFloat = 186

    private var shown: [NoteElementSummary.Element] {
        // "and 1 more" would take as much room as the one it hides
        showsAll || elements.count <= Self.shownAtFirst + 1 ? elements : Array(elements.prefix(Self.shownAtFirst))
    }

    var body: some View {
        HeightOfContent(maximum: Self.maxHeight) {
            ScrollView(.vertical) {
                ChipFlow(spacing: 6) {
                    ForEach(shown) { element in
                        chip(element)
                    }
                    if shown.count < elements.count {
                        Button("and \(elements.count - shown.count) more") { showsAll = true }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .frame(height: 26)
                            .padding(.horizontal, 4)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onChange(of: elements) {
            // A chip that's removed can't say the pointer left it
            if !elements.contains(where: { $0.id == pointedAtID }) { pointedAtID = nil }
        }
        .onChange(of: pointedAtID) { onPointAt(pointedAtID) }
    }

    private func chip(_ element: NoteElementSummary.Element) -> some View {
        let isMissing = missingIDs.contains(element.id)
        return HStack(spacing: 3) {
            if isMissing {
                Image(systemName: "eye.slash")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
            Text(element.name)
                .fontWeight(.medium)
                .lineLimit(1)
            if let onRemove {
                Button {
                    onRemove(element.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(element.name)")
            }
        }
        .foregroundStyle(isMissing ? .secondary : .primary)
        .padding(.leading, 11)
        .padding(.trailing, onRemove == nil ? 11 : 4)
        .frame(height: 26)
        .background(Capsule().fill(
            pointedAtID == element.id ? Color.loupeAccent.opacity(0.35) : Color.primary.opacity(0.1)
        ))
        .contentShape(Capsule())
        .onHover { isOver in
            if isOver {
                pointedAtID = element.id
            } else if pointedAtID == element.id {
                pointedAtID = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isMissing ? "\(element.name), not on screen right now" : element.name)
    }
}

/// Makes a scroll view as tall as what's in it, up to a limit. Measuring that and keeping it in a
/// state takes a second layout, so a new line of chips jumped in while the rest of the note was
/// still growing smoothly.
private struct HeightOfContent: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        guard let scrollView = subviews.first else { return .zero }
        let size = scrollView.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: min(size.height, maximum))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Lays chips out left to right and wraps them, like words
private struct ChipFlow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var origin = CGPoint.zero
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            // One long name takes a line to itself, shortened to fit
            size.width = min(size.width, width)
            if origin.x > 0, origin.x + size.width > width {
                origin = CGPoint(x: 0, y: origin.y + lineHeight + spacing)
                lineHeight = 0
            }
            frames.append(CGRect(origin: origin, size: size))
            origin.x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, origin.x - spacing)
        }
        return (frames, CGSize(width: widest, height: origin.y + lineHeight))
    }
}
