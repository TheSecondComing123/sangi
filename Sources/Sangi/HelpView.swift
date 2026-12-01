import SwiftUI

struct HelpView: View {
    var scale: CGFloat
    var caretIsXOR: Bool
    var examples: [String: Answer]

    private static func n(_ text: String) -> MathNode { .number(text) }
    private static func x(_ text: String) -> MathNode { .variable(text) }
    private static func power(_ base: MathNode, _ exponent: String) -> MathNode { .power(base, n(exponent)) }

    private let syntax: [(String, MathNode)] = [
        ("2^10", power(n("2"), "10")),
        ("a = 3", .multiply([x("a"), .text(" = "), n("3")])),
        ("sqrt(8)", .function("sqrt", [n("8")])),
        ("30deg", n("30°")),
        ("pi", x("π")),
        ("[1 2; 3 4]", .vector([.vector([n("1"), n("2")]), .vector([n("3"), n("4")])])),
        ("factor(x^2-1)", .multiply([.add([x("x"), n("−1")]), .add([x("x"), n("1")])])),
        ("divrem(x^2+1,x-1)", .vector([.add([x("x"), n("1")]), n("2")])),
    ]

    static let actions = [
        "d/dx x^2", "int 0..1 x^2", "solve x^2 = 4", "plot sin x",
        "2^10 mod 1000", "factor(360)", "255 to " + Words.byID[.hex]!.canonical, "1 in to cm",
    ]

    static func spelling(_ source: String, caretIsXOR: Bool) -> String {
        caretIsXOR ? source.replacingOccurrences(of: "^", with: "**") : source
    }

    private let keys: [([String], String, String)] = [
        (["⌘", "C"], "copy answer", "Command C"),
        (["↩"], "keep, or use a row", "Return"),
        (["⇥"], "accept, next form", "Tab"),
        (["⇧", "⇥"], "previous form", "Shift Tab"),
        (["↑", "↓"], "choose", "Up or down arrow"),
        (["⌘", "⌫"], "remove a row", "Command Delete"),
        (["⌘", "↩"], "status action", "Command Return"),
        (["⌘", "."], "stop", "Command period"),
        (["esc"], "dismiss, clear, close", "Escape"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.line).frame(height: Theme.hairline).accessibilityHidden(true)
            if scale == 1 { columns }
            else {
                ScrollView { columns }
                    .scrollIndicators(.visible)
                    .frame(maxHeight: max(240, (NSScreen.main?.visibleFrame.height ?? 800) * 0.8 - Theme.inputSize * scale - 48))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sangi Help")
    }

    private var columns: some View {
        let layout = scale > 1.5 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        return layout {
            column("Syntax", width: 182) {
                ForEach(syntax, id: \.0) { source, node in
                    row(source) { math(node, inputLayout: true) }
                }
            }
            Divider()
            column("Do", width: 212) {
                ForEach(Self.actions, id: \.self) { source in
                    row(source) {
                        if let node = examples[source]?.tree {
                            switch node {
                            case .plot(let curves): plot(curves)
                            case .solutions: math(node)
                            default:
                                HStack(spacing: 4) {
                                    Text(examples[source]?.approximate == true ? "≈" : "=")
                                        .foregroundStyle(Theme.fnc).accessibilityHidden(true)
                                    math(node, spoken: examples[source]?.spoken)
                                }
                                .font(Theme.math(Theme.formSize * scale))
                            }
                        }
                    }
                }
            }
            Divider()
            column("Keys", width: 212) {
                ForEach(keys, id: \.2) { caps, action, shortcut in
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            ForEach(caps, id: \.self) { cap in
                                Text(cap)
                                    .font(.system(size: Theme.formSize * scale))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 3)
                                    .background(Theme.seg, in: .rect(cornerRadius: 5))
                                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.line, lineWidth: Theme.hairline))
                            }
                        }
                        .frame(minWidth: 62, alignment: .leading)
                        Text(action).font(.system(size: Theme.buttonSize * scale))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minHeight: Theme.hit, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(shortcut), \(action)")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, Theme.textColumn)
        .padding(.trailing, 20)
        .padding(.vertical, 12)
        .foregroundStyle(Theme.ink)
    }

    private func column<Content: View>(_ title: String, width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: Theme.hintSize * scale, weight: .semibold))
                .foregroundStyle(Theme.ink3)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 5)
            content()
        }
        .padding(.leading, scale > 1.5 || title == "Syntax" ? 0 : Theme.barInset)
        .padding(.trailing, scale > 1.5 || title == "Keys" ? 0 : Theme.barInset)
        .frame(width: scale > 1.5 ? nil : width, alignment: .leading)
    }

    private func row<Content: View>(_ source: String, @ViewBuilder result: () -> Content) -> some View {
        let typed = Self.spelling(source, caretIsXOR: caretIsXOR)
        let literal = Text(typed).font(Theme.mono(Theme.hintSize * scale)).foregroundStyle(Theme.ink3)
            .accessibilityLabel("Type \(InputSyntax(typed).spoken)")
            .e2eGlyph(typed)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                literal.fixedSize()
                Spacer(minLength: 0)
                result().fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                literal
                result()
            }
        }
        .frame(minHeight: Theme.hit, alignment: .leading)
        .e2eGlyphs("help:\(source)")
        .accessibilityElement(children: .combine)
    }

    private func plot(_ curves: [PlotSeries]) -> some View {
        let width = 70 * scale, height = 22 * scale
        let points = curves.flatMap(\.segments).flatMap { $0 }
        let extent = max(0.0001, points.map { abs($0.y) }.max() ?? 1)
        return Path { path in
            for segment in curves.flatMap(\.segments) {
                let line = segment.map { CGPoint(x: ($0.x + 10) * width / 20, y: (1 - $0.y / extent) * height / 2) }
                if let start = line.first {
                    path.move(to: start)
                    for point in line.dropFirst() { path.addLine(to: point) }
                }
            }
        }
        .stroke(Theme.ink, lineWidth: 1.2)
        .frame(width: width, height: height)
        .accessibilityLabel(MathView.Plot(curves: curves).accessibilitySummary)
    }

    private func math(_ node: MathNode, inputLayout: Bool = false, spoken: String? = nil) -> some View {
        MathView(node: node, size: Theme.bodySize * scale, inlineFractions: true, inputLayout: inputLayout)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken ?? node.spoken)
    }
}
