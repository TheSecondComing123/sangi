import SwiftUI

struct HelpView: View {
    var scale: CGFloat
    var caretIsXOR: Bool
    var examples: [String: Answer]
    var useExample: (String) -> Void

    private static func n(_ text: String) -> MathNode { .number(text) }
    private static func x(_ text: String) -> MathNode { .variable(text) }
    private static func power(_ base: MathNode, _ exponent: String) -> MathNode { .power(base, n(exponent)) }

    static let syntax: [(String, MathNode)] = [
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
        "2^10 mod 1000", "factor(360)", "52 choose 5", "1 in to cm",
    ]

    struct FormExample: Sendable {
        let source: String
        let form: FormID

        func matches(_ resolution: Resolution) -> Bool {
            resolution.status.successful && (form.isAngleScale
                ? resolution.metadata.kind == .angle
                : resolution.selected == form)
        }
    }

    static let forms: [FormExample] = [
        .init(source: "255 in hex", form: .hex),
        .init(source: "x^2-1 factored", form: .factored),
        .init(source: "1/(x^2-1) in partial fractions", form: .partialFractions),
        .init(source: "11/8 as mixed", form: .mixed),
        .init(source: "1/3 to 2 dp", form: .decimal),
        .init(source: "pi/6 to degrees", form: .degrees),
        .init(source: "3+4i to polar", form: .polar),
    ].filter { Words.byID[$0.form]?.shipped == true }

    static func spelling(_ source: String, caretIsXOR: Bool) -> String {
        caretIsXOR ? source.replacingOccurrences(of: "^", with: "**") : source
    }

    static let keysFooter = "⌘C copy · ↩ keep · ⇥ next form · ⇧⇥ previous · ↑↓ choose · ⌘⌫ remove · ⌘↩ fix · ⌘. stop · esc close"

    private var visibleScreenHeight: CGFloat {
        #if DEBUG
        if E2E.enabled { return E2E.helpScreenHeight }
        #endif
        return NSScreen.main?.visibleFrame.height ?? 800
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.line).frame(height: Theme.hairline).accessibilityHidden(true)
            if scale == 1 { reference }
            else {
                ScrollView { reference }
                    .scrollIndicators(.visible)
                    .frame(maxHeight: max(240, visibleScreenHeight * 0.8 - Theme.inputSize * scale - 48))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sangi Help")
    }

    private var reference: some View {
        VStack(alignment: .leading, spacing: 8) {
            columns
            Divider()
            Text(Self.keysFooter)
                .font(.system(size: Theme.hintSize * scale))
                .foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Command C, copy. Return, keep. Tab, next form. Shift Tab, previous form. Up and down arrows, choose. Command Delete, remove. Command Return, fix. Command period, stop. Escape, close.")
                .e2eView("help-keys")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, Theme.textColumn)
        .padding(.trailing, 20)
        .padding(.vertical, 12)
        .foregroundStyle(Theme.ink)
    }

    private var columns: some View {
        let layout = scale > 1.5 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        return layout {
            column("Type", width: 170) {
                ForEach(Self.syntax, id: \.0) { source, node in
                    row(source) { math(node, inputLayout: true) }
                }
            }
            Divider()
            column("Do", width: 200) {
                ForEach(Self.actions, id: \.self) { source in
                    example(source)
                }
            }
            Divider()
            column("Forms: add as, in or to", width: 236) {
                ForEach(Self.forms, id: \.form) { row in
                    example(row.source, inlineFractions: row.form != .partialFractions && row.form != .mixed)
                }
            }
        }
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
        .padding(.leading, scale > 1.5 || title == "Type" ? 0 : Theme.barInset)
        .padding(.trailing, scale > 1.5 ? 0 : Theme.barInset)
        .frame(width: scale > 1.5 ? nil : width, alignment: .leading)
    }

    private func example(_ source: String, inlineFractions: Bool = true) -> some View {
        row(source) {
            if let answer = examples[source], let node = answer.tree {
                switch node {
                case .plot(let curves): plot(curves)
                case .solutions: math(node)
                default:
                    HStack(spacing: 4) {
                        Text(answer.approximate ? "≈" : "=")
                            .foregroundStyle(Theme.fnc).accessibilityHidden(true)
                        math(node, spoken: answer.spoken, inlineFractions: inlineFractions)
                    }
                    .font(Theme.math(Theme.formSize * scale))
                }
            }
        }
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
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Inserts this example in the expression field")
        .accessibilityAction { useExample(source) }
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

    private func math(_ node: MathNode, inputLayout: Bool = false, spoken: String? = nil,
                      inlineFractions: Bool = true) -> some View {
        MathView(node: node, size: Theme.bodySize * scale, inlineFractions: inlineFractions, inputLayout: inputLayout)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken ?? node.spoken)
    }
}

struct HelpLibraryView: View {
    let rows: [HelpLibrary.Entry]
    let selected: String?
    let examples: [String: Answer]
    let scale: CGFloat
    let caretIsXOR: Bool
    let useTemplate: (String) -> Void

    private var counts: String { "\(rows.count) \(rows.count == 1 ? "result" : "results")" }
    private var listHeight: CGFloat {
        #if DEBUG
        let screenHeight = E2E.enabled ? E2E.helpScreenHeight : NSScreen.main?.visibleFrame.height ?? 800
        #else
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        #endif
        return min(288 * scale, max(Theme.hit, screenHeight * 0.8 - 140 * scale))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Theme.line).frame(height: Theme.hairline).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Library").font(.system(size: Theme.bodySize * scale, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(counts).font(.system(size: Theme.hintSize * scale)).foregroundStyle(Theme.ink3)
                }
                if rows.isEmpty {
                    Text("No matching names")
                        .font(.system(size: Theme.buttonSize * scale))
                        .foregroundStyle(Theme.ink2)
                        .frame(minHeight: Theme.hit * scale, alignment: .leading)
                } else if rows.count <= 2 {
                    list
                } else {
                    ScrollViewReader { scroll in
                        ScrollView { list }
                            .frame(height: listHeight)
                            .onChange(of: rows.first?.id) { scroll.scrollTo("library-top", anchor: .top) }
                            .onChange(of: selected) {
                                if let selected, selected != rows.first?.id { scroll.scrollTo(selected) }
                                else { scroll.scrollTo("library-top", anchor: .top) }
                            }
                            .onChange(of: selected.flatMap { examples[$0]?.text }) {
                                if let selected, selected != rows.first?.id { scroll.scrollTo(selected) }
                            }
                    }
                }
                Divider()
                Text("↑↓ or ⇥ choose · ↩ insert · esc basics · ⌘? close")
                    .font(.system(size: Theme.hintSize * scale))
                    .foregroundStyle(Theme.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Up and down arrows or Tab, choose. Return, insert. Escape, Basics. Command question mark, close.")
            }
            .padding(.leading, Theme.textColumn)
            .padding(.trailing, Theme.barInset)
            .padding(.vertical, 12)
        }
        .foregroundStyle(Theme.ink)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Library")
    }

    private var list: some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            Color.clear.frame(height: 0).id("library-top").accessibilityHidden(true)
            ForEach(HelpLibrary.Area.allCases, id: \.self) { area in
                let entries = rows.filter { $0.area == area }
                if !entries.isEmpty {
                    Text(area.rawValue)
                        .font(.system(size: Theme.hintSize * scale, weight: .semibold))
                        .foregroundStyle(Theme.ink3)
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(entries) { entry in
                        row(entry).id(entry.id)
                    }
                }
            }
        }
    }

    private func row(_ entry: HelpLibrary.Entry) -> some View {
        let active = selected == entry.id
        return Button { useTemplate(entry.template) } label: {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        title(entry, active: active).fixedSize()
                        Spacer(minLength: 0)
                        detail(entry).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        title(entry, active: active)
                        detail(entry)
                    }
                }
                example(entry)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: Theme.hit * scale, alignment: .leading)
            .background(active ? Theme.pick : .clear, in: .rect(cornerRadius: Theme.recentRowRadius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityHint("Inserts the template in the expression field")
    }

    private func title(_ entry: HelpLibrary.Entry, active: Bool) -> some View {
        Text(entry.name)
            .font(.system(size: Theme.formSize * scale, weight: active ? .semibold : .regular))
            .foregroundStyle(Theme.fnc)
    }

    private func detail(_ entry: HelpLibrary.Entry) -> some View {
        Text(entry.description)
            .font(.system(size: Theme.formSize * scale))
            .foregroundStyle(Theme.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func example(_ entry: HelpLibrary.Entry) -> some View {
        let signature = HelpView.spelling(entry.template, caretIsXOR: caretIsXOR)
        let expression = HelpView.spelling(entry.example, caretIsXOR: caretIsXOR)
        let answer = examples[entry.id].flatMap { $0.text.count <= 48 && !$0.text.isEmpty ? $0 : nil }
        return VStack(alignment: .leading, spacing: 3) {
            Text(signature)
                .font(Theme.mono(Theme.hintSize * scale))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            if signature != expression || answer != nil {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if signature != expression {
                        Text(expression)
                            .font(Theme.mono(Theme.hintSize * scale))
                            .foregroundStyle(Theme.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let answer {
                        Text(answer.approximate ? "≈" : "=")
                            .foregroundStyle(Theme.fnc)
                            .accessibilityHidden(true)
                        Text(answer.text)
                            .foregroundStyle(Theme.ink)
                            .accessibilityLabel(answer.spoken)
                    }
                }
                .font(Theme.math(Theme.bodySize * scale))
                if let answer, let condition = answer.conditionText ?? answer.note {
                    Text(condition)
                        .font(.system(size: Theme.hintSize * scale))
                        .foregroundStyle(Theme.ink3)
                        .accessibilityLabel(answer.visibleConditions.isEmpty ? condition :
                                                answer.visibleConditions.map(\.spokenRestriction).joined(separator: ", "))
                }
            }
        }
    }
}
