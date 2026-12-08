import SwiftUI

/// Keeps each chip at its ideal width and lays out the quiet slot against the right edge.
struct FormsArrangement {
    let chips: [CGRect]
    let tracks: [CGRect]
    let hint: CGRect
    let slot: CGRect
    let height: CGFloat

    init(width: CGFloat, sizes: [CGSize], hint: CGSize, slot: CGSize, slotOnOwnLine: Bool) {
        let inset = Theme.formTrackInset
        let gap = Theme.rowGap
        var chips: [CGRect] = []
        var tracks: [CGRect] = []
        let lineHeight = max(Theme.hit, sizes.map(\.height).max() ?? 0, hint.height)
        var x = inset
        var y: CGFloat = 0
        for size in sizes {
            if x > inset, x + size.width + inset > width {
                tracks.append(CGRect(x: 0, y: y, width: x + inset, height: lineHeight))
                x = inset
                y += lineHeight + inset
            }
            chips.append(CGRect(x: x, y: y + (lineHeight - size.height) / 2, width: size.width, height: size.height))
            x += size.width
        }
        if !sizes.isEmpty { tracks.append(CGRect(x: 0, y: y, width: x + inset, height: lineHeight)) }

        var end = x + inset
        var hintFrame = CGRect.zero
        if hint.width > 0 {
            if end + gap + hint.width > width {
                end = 0
                y += lineHeight + inset
            }
            let start = end == 0 ? Theme.formTrackPull : end + gap
            hintFrame = CGRect(x: start, y: y + (lineHeight - hint.height) / 2, width: hint.width, height: hint.height)
            end = hintFrame.maxX
        }
        let rowBottom = y + lineHeight
        let slotBelow = slot.height > 0 && (slotOnOwnLine || end + gap + slot.width > width || slot.height > lineHeight)
        let slotFrame = slot.height == 0 ? .zero : slotBelow
            ? CGRect(x: Theme.formTrackPull, y: rowBottom + 4, width: width - Theme.formTrackPull, height: slot.height)
            : CGRect(x: width - slot.width, y: y + (lineHeight - slot.height) / 2, width: slot.width, height: slot.height)
        self.chips = chips
        self.tracks = tracks
        self.hint = hintFrame
        self.slot = slotFrame
        self.height = max(rowBottom, slotFrame.maxY)
    }
}

enum FormsLayoutRole: LayoutValueKey, Equatable {
    case track(Int), chip, hint, slot
    static let defaultValue = Self.chip
}

struct FormsLayout: Layout {
    let slotOnOwnLine: Bool

    private func arrangement(_ subviews: Subviews, width: CGFloat) -> FormsArrangement {
        let sizes = subviews.compactMap { $0[FormsLayoutRole.self] == .chip ? $0.sizeThatFits(.unspecified) : nil }
        let hint = subviews.first { $0[FormsLayoutRole.self] == .hint }?.sizeThatFits(.unspecified) ?? .zero
        let note = subviews.first { $0[FormsLayoutRole.self] == .slot }
        let slot = note?.sizeThatFits(.init(width: max(0, width - Theme.formTrackPull), height: nil)) ?? .zero
        return FormsArrangement(width: width, sizes: sizes, hint: hint, slot: slot, slotOnOwnLine: slotOnOwnLine)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? BarController.width - Theme.textColumn + Theme.formTrackPull - Theme.barInset
        return CGSize(width: width, height: arrangement(subviews, width: width).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(subviews, width: bounds.width)
        var chips = layout.chips.makeIterator()
        for subview in subviews {
            let frame: CGRect
            switch subview[FormsLayoutRole.self] {
            case .track(let index):
                frame = layout.tracks.indices.contains(index) ? layout.tracks[index].insetBy(dx: 0, dy: 1) : .zero
            case .chip: frame = chips.next() ?? .zero
            case .hint: frame = layout.hint
            case .slot: frame = layout.slot
            }
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct MoreFormsAnchor: NSViewRepresentable {
    let model: BarModel

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView()
        model.openMoreForms = { [weak anchor, weak model] in
            guard let anchor, anchor.window != nil, let model else { return }
            Self.open(model, at: anchor)
        }
        return anchor
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private static func open(_ model: BarModel, at anchor: NSView) {
        let forms = model.beginMoreForms()
        guard !forms.isEmpty else { return }
        defer { model.dismissMoreForms() }
        let menu = NSMenu()
        let actions = forms.map { form in
            let action = ItemAction { model.select(form) }
            let title = switch form {
            case .partialFractions: "Partial Fractions"
            case .division: "Long Division"
            case .horner: "Horner Form"
            case .vertex: "Vertex Form"
            default: model.title(for: form)
            }
            let item = NSMenuItem(title: title, action: #selector(ItemAction.run), keyEquivalent: "")
            item.target = action
            let phrase = "type “\(model.formPhrase(form))”"
            item.toolTip = model.isDeferredForm(form) ? "Computed when chosen · \(phrase)" : phrase
            item.state = model.shownForm == form ? .on : .off
            menu.addItem(item)
            return action
        }
        _ = withExtendedLifetime(actions) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: anchor)
        }
    }
}

/// The status row's pull-down: each fix as its label then its value in the math face, the first one marked ⌘↩.
struct ReadingsAnchor: NSViewRepresentable {
    let model: BarModel

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView()
        model.openReadings = { [weak anchor, weak model] in
            guard let anchor, anchor.window != nil, let model else { return }
            Self.open(model, at: anchor)
        }
        return anchor
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private static func open(_ model: BarModel, at anchor: NSView) {
        let fixes = model.beginReadings()
        guard !fixes.isEmpty else { return }
        var chosen: Int?
        let menu = NSMenu(title: "Readings")
        let font = NSFont.menuFont(ofSize: 0)
        // The values line up in one column after the widest label.
        let column = NSMutableParagraphStyle()
        let widest = fixes.map { ($0.label as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        column.tabStops = [NSTextTab(textAlignment: .left, location: ceil(widest) + 24)]
        let actions = fixes.enumerated().map { index, fix in
            let action = ItemAction { chosen = index }
            let title = NSMutableAttributedString(string: fix.label, attributes: [.font: font, .paragraphStyle: column])
            if !fix.example.isEmpty {
                let math = NSFont(name: "STIX Two Math", size: font.pointSize + 2) ?? font
                title.append(NSAttributedString(string: "\t" + fix.example, attributes: [.font: math, .paragraphStyle: column]))
            }
            let item = NSMenuItem(title: fix.accessibilityName, action: #selector(ItemAction.run), keyEquivalent: index == 0 ? "\r" : "")
            item.attributedTitle = title
            item.target = action
            menu.addItem(item)
            return action
        }
        _ = withExtendedLifetime(actions) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height), in: anchor)
        }
        model.endReadings(choosing: chosen)
    }
}

@MainActor private final class ItemAction: NSObject {
    private let select: () -> Void

    init(select: @escaping () -> Void) { self.select = select }

    @objc func run() { select() }
}
