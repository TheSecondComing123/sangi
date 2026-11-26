import SwiftUI
import Charts

/// Draws a MathNode as typeset math: stacked fractions, radicals, raised exponents, library names in purple.
/// Spacing follows TeX: medium space around binary operators, none for implicit multiplication.
struct MathView: View {
    let node: MathNode
    var size: CGFloat = Theme.answerSize
    var inlineFractions = false
    var inputLayout = false

    fileprivate static let fractionNumber = #/([−-]?)([0-9]+)\s*[/∕]\s*([0-9]+)/#
    fileprivate static let scientificNumber = /([−-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+))[Ee]([+−-]?[0-9]+)/
    fileprivate static let repeatingNumber = /([−-]?[0-9]*\.[0-9]*)¯([0-9]+)/

    var body: some View { render(node, size) }

    private func render(_ node: MathNode, _ s: CGFloat) -> AnyView {
        switch node {
        case .number(let v):
            if let m = v.wholeMatch(of: Self.fractionNumber) {
                let value = fraction(.number(String(m.2)), .number(String(m.3)), s)
                return m.1.isEmpty ? value : AnyView(row([glyph("−", s), value]))
            }
            if let m = v.wholeMatch(of: Self.scientificNumber) {
                return AnyView(row([glyph(String(m.1), s), binary(inputLayout ? "·" : "×", s),
                                    render(.power(.number("10"), .number(String(m.2))), s)]))
            }
            if let m = v.wholeMatch(of: Self.repeatingNumber) { return repeating(String(m.1), String(m.2), s) }
            return glyph(Self.grouped(v), s)
        case .variable(let v): return glyph(Self.mathItalic(v), s)
        case .unit(let v): return inputLayout ? glyph(v, s) : AnyView(glyph(v, s).padding(.leading, s * Theme.punctuationSpace))
        case .text(let v):
            if v == "…" { return AnyView(glyph(v, s).foregroundStyle(Theme.ink3)) }
            if inputLayout, [" + ", " − ", " · ", " ⊕ "].contains(v) {
                return binary(v.trimmingCharacters(in: .whitespaces), s)
            }
            if inputLayout, [" mod ", " xor "].contains(v) {
                return AnyView(binary(v.trimmingCharacters(in: .whitespaces), s).foregroundStyle(Theme.fnc))
            }
            if inputLayout, v == " to " {
                return AnyView(glyph("to", s).padding(.horizontal, s * Theme.relationSpace))
            }
            if inputLayout, v == " = " {
                return AnyView(glyph("=", s).padding(.horizontal, s * Theme.relationSpace))
            }
            return glyph(inputLayout && v == "-" ? "−" : v, s)
        case .parens(let inner): return AnyView(row([glyph("(", s), render(inner, s), glyph(")", s)]))
        case .negate(let inner): return AnyView(row([glyph("−", s), render(inner.isSum ? .parens(inner) : inner, s)]))
        case .divide(.unit(let a), .unit(let b)):
            return render(.unit("\(a)/\(b)"), s)
        case .divide(let a, let b): return fraction(a, b, s)
        case .power(let base, let exponent):
            let script: MathNode
            if inputLayout, case .parens(let grouped) = exponent { script = grouped } else { script = exponent }
            return AnyView(row([render(inputLayout || base.isAtom ? base : .parens(base), s),
                                AnyView(render(script, s * Theme.scriptScale).alignmentGuide(VerticalAlignment.center) { $0[.bottom] })]))
        case .add(let terms):
            return AnyView(row(terms.enumerated().map { i, term in
                guard i > 0 else { return render(term, s) }
                if let positive = term.unsignedTerm {
                    return AnyView(row([binary("−", s), render(positive.isSum ? .parens(positive) : positive, s)]))
                }
                return AnyView(row([binary("+", s), render(term, s)]))
            }))
        case .multiply(let factors):
            if !inputLayout, case .divide(let coefficient, let denominator)? = factors.first,
               case .number = coefficient, case .number = denominator,
               factors.dropFirst().allSatisfy({ if case .variable = $0 { true } else { false } }) {
                return fraction(.multiply([coefficient] + factors.dropFirst()), denominator, s)
            }
            var views: [AnyView] = []
            for (i, factor) in factors.enumerated() {
                if !inputLayout, i > 0, Self.needsTimes(between: factors[i - 1], and: factor) { views.append(binary("·", s)) }
                views.append(render(factor.isSum ? .parens(factor) : factor, s))
            }
            return AnyView(row(views))
        case .function(let name, let args):
            if inputLayout, name == "∫", args.count == 4 {
                return AnyView(row([
                    AnyView(glyph("∫", s * 1.3).foregroundStyle(Theme.fnc)),
                    AnyView(VStack(spacing: 0) { render(args[1], s * Theme.scriptScale); render(args[0], s * Theme.scriptScale) }
                        .padding(.trailing, 6)),
                    render(args[2], s),
                    AnyView(glyph("d", s).foregroundStyle(Theme.fnc).padding(.leading, 6)),
                    render(args[3], s),
                ]))
            }
            if inputLayout, args.isEmpty { return functionHead(name, s) }
            if inputLayout, ["ncr", "binomial", "comb"].contains(name.lowercased()), args.count == 2 {
                let inner = s * Theme.fractionScale
                return AnyView(row([glyph("(", s), AnyView(VStack(spacing: 0) {
                    render(args[0], inner)
                    render(args[1], inner)
                }.padding(.horizontal, s * 0.08)), glyph(")", s)]))
            }
            if name == "√" || name == "sqrt", args.count == 1 { return radical(args[0], s) }
            if name == "abs", args.count == 1 { return AnyView(row([glyph("|", s), render(args[0], s), glyph("|", s)])) }
            if !inputLayout, name == "ln", args.count == 1, case .variable = args[0] {
                return AnyView(row([AnyView(functionHead(name, s).padding(.trailing, s * Theme.binarySpace)), render(args[0], s)]))
            }
            var views = [functionHead(name, s), glyph("(", s)]
            for (i, arg) in args.enumerated() {
                if i > 0 { views.append(AnyView(glyph(",", s).padding(.trailing, s * Theme.punctuationSpace))) }
                views.append(render(arg, s))
            }
            views.append(glyph(")", s))
            return AnyView(row(views))
        case .vector(let items):
            let rows = items.map { item -> [MathNode] in if case .vector(let cells) = item { cells } else { [item] } }
            return matrix(rows, s)
        case .solutions(let name, let approximate, let roots):
            var views = [AnyView(render(.variable(name), s).foregroundStyle(Theme.ink3)),
                         AnyView(glyph(approximate ? "≈" : "=", Theme.relationSize).foregroundStyle(Theme.fnc)
                            .padding(.horizontal, s * Theme.relationSpace))]
            for (i, root) in roots.enumerated() {
                if i > 0 { views.append(AnyView(glyph(",", s).padding(.trailing, s * Theme.punctuationSpace))) }
                views.append(render(root, s))
            }
            return AnyView(row(views))
        case .plot: return glyph("Plot", s)
        }
    }

    struct Plot: View {
        let curves: [PlotSeries]

        private var dash: [[CGFloat]] { [[], [5, 4], [2, 3], [8, 3, 2, 3], [9, 5], [3, 5, 1, 5]] }

        var body: some View {
            let magnitudes = curves.flatMap(\.segments).flatMap { $0.map { abs($0.y) } }.sorted()
            let extent = magnitudes.isEmpty ? 1 : magnitudes[magnitudes.count * 19 / 20]
            let tick = extent <= 1.2 ? 1 : pow(10, ceil(log10(extent)))
            VStack(alignment: .leading, spacing: 0) {
                chart(tick)
                legend.frame(minHeight: Theme.hit).padding(.top, 10).padding(.bottom, Theme.rowInset)
                    .accessibilityHidden(true)
            }
            .padding(.leading, Theme.textColumn)
            .padding(.trailing, Theme.barInset)
        }

        private func chart(_ tick: Double) -> some View {
            Chart {
                RuleMark(x: .value("x = 0", 0)).foregroundStyle(Theme.edge)
                RuleMark(y: .value("y = 0", 0)).foregroundStyle(Theme.edge)
                ForEach(curves.indices, id: \.self) { i in
                    ForEach(curves[i].segments.indices, id: \.self) { path in
                        ForEach(curves[i].segments[path], id: \.x) { point in
                            line(point, curve: i, path: path)
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .chartXScale(domain: -10.0...10.0)
            .chartYScale(domain: (-1.2 * tick)...(1.2 * tick))
            .chartXAxis {
                AxisMarks(values: [-10, -5, 5, 10]) { mark in
                    AxisGridLine().foregroundStyle(Theme.line)
                    let position = mark.as(Int.self)
                    AxisValueLabel(anchor: position == -10 ? .leading : position == 10 ? .trailing : .center) {
                        if let position { Text(tickLabel(Double(position))) }
                    }.foregroundStyle(Theme.ink3)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: [-tick, tick]) {
                    AxisGridLine().foregroundStyle(Theme.line)
                }
            }
            .chartPlotStyle { $0.clipped() }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let frame = proxy.plotFrame {
                        let plot = geometry[frame]
                        ForEach([-tick, tick], id: \.self) { value in
                            if let y = proxy.position(forY: value) {
                                Text(tickLabel(value))
                                    .font(.system(size: Theme.hintSize))
                                    .foregroundStyle(Theme.ink3)
                                    .position(x: plot.minX + Theme.barInset + 11 - Theme.textColumn, y: plot.minY + y)
                            }
                        }
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .frame(height: 214)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(accessibilitySummary)
        }

        var accessibilitySummary: String {
            let lines = curves.enumerated().map { i, curve in
                let parts = InputSyntax(curve.label).nodes
                return parts.map(\.spoken).joined(separator: " ") + (i == 0 ? ", solid" : ", dashed")
            }
            let variables = Set(curves.map { Reading.plotVariable(in: $0.label[...]) })
            let axis = variables.count == 1 ? variables.first ?? "x" : "the horizontal axis"
            return "Graph of " + lines.joined(separator: "; ") + ", for \(axis) from minus 10 to 10"
        }

        private func tickLabel(_ value: Double) -> String {
            value.formatted(.number.grouping(.never)).replacingOccurrences(of: "-", with: "−")
        }

        private func line(_ point: PlotSeries.Point, curve: Int, path: Int) -> some ChartContent {
            let x = PlottableValue.value("x", point.x)
            let y = PlottableValue.value(curves[curve].label, point.y)
            let series = PlottableValue.value("Curve", "\(curve)-\(path)")
            return LineMark(x: x, y: y, series: series)
                .foregroundStyle(curve == 0 ? Theme.ink : Theme.ink3)
                .lineStyle(StrokeStyle(lineWidth: curve == 0 ? 1.8 : 1.6, dash: dash[curve % dash.count]))
        }

        private var legend: some View {
            HStack(spacing: 20) {
                ForEach(curves.indices, id: \.self) { i in
                    HStack(spacing: 6) {
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: 2))
                            p.addLine(to: CGPoint(x: 22, y: 2))
                        }
                        .stroke(i == 0 ? Theme.ink : Theme.ink3,
                                style: StrokeStyle(lineWidth: i == 0 ? 1.8 : 1.6, dash: dash[i % dash.count]))
                        .frame(width: 22, height: 4)
                        InputMath(source: curves[i].label, size: Theme.bodySize, compact: true)
                    }
                }
            }
            .foregroundStyle(Theme.ink3)
        }
    }

    private func functionHead(_ name: String, _ size: CGFloat) -> AnyView {
        guard inputLayout, name == "log₁₀" else { return AnyView(glyph(name, size).foregroundStyle(Theme.fnc)) }
        return AnyView(HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("log").font(Theme.math(size)).foregroundStyle(Theme.fnc)
            Text("10").font(Theme.math(size * Theme.scriptScale)).baselineOffset(-size * 0.2)
        }.fixedSize())
    }

    private func row(_ views: [AnyView]) -> some View {
        HStack(alignment: .center, spacing: 0) { ForEach(views.indices, id: \.self) { views[$0] } }
    }

    private func glyph(_ text: String, _ s: CGFloat) -> AnyView {
        AnyView(Text(text).font(Theme.math(s)).fixedSize())
    }

    private func binary(_ op: String, _ s: CGFloat) -> AnyView {
        AnyView(glyph(op, s).padding(.horizontal, s * Theme.binarySpace))
    }

    private static func needsTimes(between left: MathNode, and right: MathNode) -> Bool {
        if case .text("…") = right { return true }
        if right.isNumeral {
            if case .power = left { return true }
            return left.isNumeral
        }
        if case .variable(let a) = left, case .variable(let b) = right { return a.count > 1 || b.count > 1 }
        return false
    }

    private func fraction(_ a: MathNode, _ b: MathNode, _ s: CGFloat) -> AnyView {
        if inlineFractions {
            let script = s * Theme.scriptScale
            return AnyView(row([
                AnyView(render(a, script).offset(y: -s * 0.18)),
                glyph("⁄", s),
                AnyView(render(b, script).offset(y: s * 0.18)),
            ]))
        }
        let inner = max(s * Theme.fractionScale, Theme.hintSize)
        return AnyView(VStack(spacing: s * 0.08) {
            render(a, inner)
            Rectangle().frame(height: max(Theme.mathRule, s * 0.045))
            render(b, inner)
        }
        .fixedSize()
        .padding(.horizontal, s * 0.08))
    }

    /// A drawn radical: the hook grows with its contents and its bar runs the full width, joined to the hook.
    private func radical(_ x: MathNode, _ s: CGFloat) -> AnyView {
        let hook = s * 0.47   // 14 at the 30 pt answer line
        return AnyView(render(x, s)
            .padding(.leading, hook + s * 0.06)
            .padding(.trailing, s * 0.08)
            .padding(.top, s * 0.1)
            .overlay { RadicalSign(hook: hook).stroke(style: StrokeStyle(lineWidth: max(Theme.mathRule, s * 0.053), lineCap: .round, lineJoin: .round)) }
            .fixedSize())
    }

    /// A repeating decimal: the period under a bar just above the digits (0.476190 with 476190 barred).
    private func repeating(_ head: String, _ period: String, _ s: CGFloat) -> AnyView {
        AnyView(row([glyph(head, s), AnyView(Text(period).font(Theme.math(s)).fixedSize()
            .overlay(alignment: Alignment(horizontal: .center, vertical: .firstTextBaseline)) {
                Rectangle().frame(height: max(Theme.mathRule, s * 0.045)).alignmentGuide(.firstTextBaseline) { $0[.bottom] + s * 0.76 }
            })]))
    }

    private func matrix(_ rows: [[MathNode]], _ s: CGFloat) -> AnyView {
        let inner = s * 0.8
        return AnyView(Grid(horizontalSpacing: s * 0.6, verticalSpacing: s * 0.58) {
            ForEach(rows.indices, id: \.self) { r in
                GridRow { ForEach(rows[r].indices, id: \.self) { c in render(rows[r][c], inner) } }
            }
        }
        .padding(.horizontal, s * 0.3)
        .padding(.vertical, s * 0.1)
        .overlay { Brackets(weight: max(Theme.mathRule, s * 0.045)) }
        .fixedSize())
    }

    /// Digit grouping: thin spaces in threes, only from five digits up (242 199 768, but 1471).
    static func grouped(_ numeral: String) -> String {
        let sign = numeral.hasPrefix("−") ? "−" : ""
        let body = numeral.dropFirst(sign.count)
        let integer = body.prefix { $0.isASCII && $0.isNumber }
        guard integer.count >= 5 else { return numeral }
        var out = ""
        for (i, digit) in integer.enumerated() {
            if i > 0 && (integer.count - i) % 3 == 0 { out.append("\u{2009}") }
            out.append(digit)
        }
        return sign + out + body.dropFirst(integer.count)
    }

    /// Single Latin letters in math italic (𝑥, 𝑦, ℎ), as TeX sets variables; everything else upright.
    static func mathItalic(_ name: String) -> String {
        guard name.count == 1, let scalar = name.unicodeScalars.first, scalar.isASCII, scalar.properties.isAlphabetic else { return name }
        if scalar == "h" { return "ℎ" }
        let base: UInt32 = scalar.value >= 97 ? 0x1D44E - 97 : 0x1D434 - 65
        return Unicode.Scalar(base + scalar.value).map { String($0) } ?? name
    }
}

extension MathNode {
    fileprivate var unsignedTerm: MathNode? {
        switch self {
        case .negate(let x): return x
        case .number(let v) where v.hasPrefix("−") || v.hasPrefix("-"):
            return .number(String(v.dropFirst()))
        case .multiply(let terms):
            guard let first = terms.first?.unsignedTerm else { return nil }
            return .multiply([first] + terms.dropFirst())
        default: return nil
        }
    }

    @MainActor var spoken: String {
        switch self {
        case .number(let v):
            if let positive = unsignedTerm { return "minus " + positive.spoken }
            if let m = v.wholeMatch(of: MathView.fractionNumber) { return "\(m.2) over \(m.3)" }
            if let m = v.wholeMatch(of: MathView.scientificNumber) {
                return "\(m.1) times ten to the power of \(MathNode.number(String(m.2)).spoken)"
            }
            if let m = v.wholeMatch(of: MathView.repeatingNumber) { return "\(m.1) \(m.2) repeating" }
            return v
        case .variable(let v), .unit(let v), .text(let v): return v
        case .divide(.unit(let a), .unit(let b)): return "\(a) per \(b)"
        case .divide(let a, let b): return "fraction \(a.spoken) over \(b.spoken), end fraction"
        case .power(let a, let b): return "\(a.spoken) to the power of \(b.spoken)"
        case .negate(let x): return "minus \(x.spoken)"
        case .parens(let x): return "open parenthesis, \(x.spoken), close parenthesis"
        case .multiply(let terms): return terms.map(\.spoken).joined(separator: " times ")
        case .add(let terms):
            return terms.enumerated().map { i, term in
                if i == 0 { return term.spoken }
                if let positive = term.unsignedTerm { return " minus " + positive.spoken }
                return " plus " + term.spoken
            }.joined()
        case .function(let name, let args):
            if (name == "√" || name == "sqrt"), let x = args.first, args.count == 1 {
                return "square root of \(x.spoken), end root"
            }
            return "\(name) of " + args.map(\.spoken).joined(separator: ", ")
        case .vector(let items):
            return "matrix " + items.map { item in
                if case .vector(let cells) = item { return cells.map(\.spoken).joined(separator: ", ") }
                return item.spoken
            }.joined(separator: ", next row, ") + ", end matrix"
        case .solutions(let name, let approximate, let roots):
            return name + (approximate ? " approximately " : " equals ") + roots.map(\.spoken).joined(separator: ", ")
        case .plot(let curves): return "Plot of " + curves.map(\.label).joined(separator: ", ")
        }
    }
}

/// √ as a path: a short tick, a stroke down to the baseline, a long stroke up to the top, then the bar.
private struct RadicalSign: Shape {
    var hook: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.58))
        path.addLine(to: CGPoint(x: rect.minX + hook * 0.2, y: rect.minY + rect.height * 0.5))
        path.addLine(to: CGPoint(x: rect.minX + hook * 0.52, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + hook, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

/// Square brackets drawn to the height of whatever they enclose.
private struct Brackets: Shape {
    var weight: CGFloat

    func path(in rect: CGRect) -> Path {
        let arm = min(rect.width * 0.08, 7)
        var path = Path()
        for x in [rect.minX, rect.maxX] {
            let dx = x == rect.minX ? arm : -arm
            path.move(to: CGPoint(x: x + dx, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + dx, y: rect.maxY))
        }
        return path.strokedPath(StrokeStyle(lineWidth: weight))
    }
}
