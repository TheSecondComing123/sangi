import SwiftUI
import Charts

/// Draws a MathNode as typeset math: stacked fractions, radicals, raised exponents, library names in purple.
/// Spacing follows TeX: medium space around binary operators, none for implicit multiplication.
struct MathView: View {
    let node: MathNode
    var size: CGFloat = Theme.answerSize
    var inlineFractions = false
    var linearFractions = false
    var inputLayout = false
    var baselineLayout = false
    var leadingFraction = false
    var muted = false
    var stackedFit = false

    private var functionInk: Color { muted ? Theme.ink3 : Theme.fnc }

    var body: some View { render(node, size) }

    private func render(_ node: MathNode, _ s: CGFloat) -> AnyView {
        switch node {
        case .continuedFraction(let fraction):
            let prefix = "[" + fraction.prefix.replacingOccurrences(of: "-", with: "−")
            if fraction.period.isEmpty { return glyph(prefix + "]", s) }
            return AnyView(row([repeating(prefix, fraction.period.replacingOccurrences(of: "-", with: "−"), s), glyph("]", s)]))
        case .number(let v):
            if let m = v.wholeMatch(of: MathNode.fractionNumber) {
                let value = fraction(.number(String(m.2)), .number(String(m.3)), s)
                return m.1.isEmpty ? value : AnyView(row([glyph("−", s), value]))
            }
            if let m = v.wholeMatch(of: MathNode.scientificNumber) {
                return AnyView(row([glyph(String(m.1), s), binary(inputLayout ? "·" : "×", s),
                                    render(.power(.number("10"), .number(String(m.2))), s)]))
            }
            if let m = v.wholeMatch(of: MathNode.repeatingNumber) { return repeating(String(m.1), String(m.2), s) }
            return glyph(Self.grouped(v), s)
        case .variable(let v), .formalVariable(let v): return glyph(Self.mathItalic(v), s)
        case .unit(let v): return inputLayout || v == "°" || v == "′" || v == "″" || v == "%" ? glyph(v, s) : AnyView(glyph(v, s).padding(.leading, s * Theme.punctuationSpace))
        case .formWord(let v): return AnyView(Text(v).font(.system(size: s)).foregroundStyle(Theme.ink).fixedSize().e2eGlyph(v))
        case .filler(let v): return AnyView(Text(v).font(.system(size: s)).foregroundStyle(Theme.ink3).fixedSize().e2eGlyph(v))
        case .temporal(let text, _): return glyph(text, s)
        case .text(let v):
            if v == "…" { return AnyView(glyph(v, s).foregroundStyle(Theme.ink3)) }
            if inputLayout, [" + ", " − ", " · ", " ⊕ "].contains(v) {
                return binary(v.trimmingCharacters(in: .whitespaces), s)
            }
            if inputLayout, [" mod ", " xor "].contains(v) {
                return AnyView(binary(v.trimmingCharacters(in: .whitespaces), s).foregroundStyle(functionInk))
            }
            if inputLayout, v == " to " {
                return AnyView(glyph("to", s).padding(.horizontal, s * Theme.relationSpace))
            }
            if inputLayout, v == " = " {
                return AnyView(glyph("=", s).padding(.horizontal, s * Theme.relationSpace))
            }
            return glyph(inputLayout && v == "-" ? "−" : v, s)
        case .integerResult(let result):
            let text = result.text(numeral: Self.grouped, variable: Self.mathItalic("x"))
            if case .bezout(let gcd, _, _, _, _) = result, let relation = text.range(of: " = ") {
                let equals = AnyView(glyph("=", s * Theme.relationSize / Theme.answerSize)
                    .foregroundStyle(functionInk).padding(.horizontal, s * Theme.relationSpace))
                return AnyView(row([render(.number(gcd), s), equals, glyph(String(text[relation.upperBound...]), s)]))
            }
            return glyph(text, s)
        case .parens(let inner): return AnyView(row([glyph("(", s), render(inner, s), glyph(")", s)]))
        case .negate(let inner): return AnyView(row([glyph("−", s), render(inner.isSum ? .parens(inner) : inner, s)]))
        case .divide(.unit(let a), .unit(let b)):
            return render(.unit("\(a)/\(b)"), s)
        case .divide(let a, let b): return fraction(a, b, s)
        case .mixed(let whole, .divide(let numerator, let denominator)):
            return AnyView(row([render(whole, s), fraction(numerator, denominator, s)]))
        case .mixed(let whole, let fraction):
            return AnyView(row([render(whole, s), render(fraction, s)]))
        case .unitParts(let parts, let negative):
            return AnyView(row((negative ? [glyph("−", s)] : []) + parts.enumerated().map { index, part in
                let view = render(part, s)
                return index == 0 ? view : AnyView(view.padding(.leading, s * Theme.relationSpace))
            }))
        case .complexPhase(let magnitude, let phase, let notation):
            if notation == .exponential { return render(MathNode.euler(magnitude, phase), s) }
            return AnyView(row([render(magnitude.isSum ? .parens(magnitude) : magnitude, s),
                                binary("∠", s), render(MathNode.polarAngle(phase, notation), s)]))
        case .power(let base, let exponent):
            let script: MathNode
            if inputLayout, case .parens(let grouped) = exponent { script = grouped } else { script = exponent }
            let lift = baselineLayout ? Self.baselineFromCenter(s) : 0
            let alignment = rowAlignment
            return AnyView(row([render(inputLayout || base.isAtom ? base : .parens(base), s),
                                AnyView(render(script, s * Theme.scriptScale).alignmentGuide(alignment) { $0[.bottom] + lift })]))
        case .add(let terms):
            return AnyView(row(sumTerms(terms, s)))
        case .horner(let start, let steps):
            var parts = Array(repeating: glyph("(", s), count: steps.count)
            parts.append(render(start, s))
            for step in steps {
                parts += [glyph(")", s), render(step.factor, s)]
                if let offset = step.offset {
                    let positive = offset.unsignedTerm
                    parts += [binary(positive == nil ? "+" : "−", s), render(positive ?? offset, s)]
                }
            }
            return AnyView(row(parts))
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
        case .function(let name, let args, _):
            if inputLayout, name == "∫", (2...4).contains(args.count) {
                var parts = [AnyView(glyph("∫", s * 1.3).foregroundStyle(functionInk))]
                if args.count >= 3 {
                    parts.append(axisAligned(VStack(spacing: 0) {
                        render(args[1], s * Theme.scriptScale)
                        render(args[0], s * Theme.scriptScale)
                    }.padding(.trailing, 6), size: s * 1.3))
                }
                parts.append(render(args[args.count == 2 ? 0 : 2], s))
                if args.count != 3, let variable = args.last {
                    parts.append(AnyView(glyph("d", s).foregroundStyle(functionInk).padding(.leading, 6)))
                    parts.append(render(variable, s))
                }
                return AnyView(row(parts))
            }
            if inputLayout, args.isEmpty { return functionHead(name, s) }
            if inputLayout, ["ncr", "binomial", "comb"].contains(name.lowercased()), args.count == 2 {
                let inner = s * Theme.fractionScale
                return AnyView(row([glyph("(", s), axisAligned(VStack(spacing: 0) {
                    render(args[0], inner)
                    render(args[1], inner)
                }.padding(.horizontal, s * 0.08), size: s), glyph(")", s)]))
            }
            if name == "√" || name == "sqrt", args.count == 1 { return radical(args[0], s) }
            if name == "abs", args.count == 1 { return AnyView(row([glyph("|", s), render(args[0], s), glyph("|", s)])) }
            if !inputLayout, name == "ln", args.count == 1, case .function("abs", _, _) = args[0] {
                return AnyView(row([functionHead(name, s), render(args[0], s)]))
            }
            if !inputLayout, name == "ln", args.count == 1, case .variable = args[0] {
                return AnyView(row([AnyView(functionHead(name, s).padding(.trailing, s * Theme.binarySpace)), render(args[0], s)]))
            }
            var views = [name == "RootOf" ? glyph(name, s) : functionHead(name, s), glyph("(", s)]
            for (i, arg) in args.enumerated() {
                if i > 0 { views.append(AnyView(glyph(",", s).padding(.trailing, s * Theme.punctuationSpace))) }
                views.append(render(arg, s))
            }
            views.append(glyph(")", s))
            return AnyView(row(views))
        case .vector(let items):
            return matrix(MathNode.rows(of: items), s)
        case .coefficients(let items):
            let entries = items.enumerated().flatMap { index, item in
                index == 0 ? [render(item, s)] : [comma(s), render(item, s)]
            }
            return axisAligned(row(entries)
                .padding(.horizontal, s * 0.3)
                .padding(.vertical, s * 0.1)
                .overlay { Brackets(weight: max(Theme.mathRule, s * 0.045)) }
                .fixedSize(), size: s)
        case .echelon(let matrix):
            return render(matrix, s)
        case .augmentedRREF(let names, let rows):
            return matrix(rows, s, augmentedNames: names)
        case .affineSolution(let names, let parameters, _, let particular, let directions):
            if parameters.isEmpty, !names.isEmpty {
                return AnyView(row(zip(names, particular).enumerated().flatMap { index, entry -> [AnyView] in
                    let assignment = render(.solutions(entry.0, approximate: false, [entry.1]), s)
                    return index == 0 ? [assignment] : [comma(s), assignment]
                }))
            }
            return AnyView(row(affineTerms(names: names, parameters: parameters, particular: particular,
                                           directions: directions, size: s)))
        case .basis(let matrix, _):
            return matrix == .vector([]) ? glyph("{0}", s) : render(matrix, s)
        case .interval(let name, let lower, let upper, let closedLower, let closedUpper):
            return AnyView(row([render(lower, s), binary(closedLower ? "≤" : "<", s), render(.variable(name), s),
                                binary(closedUpper ? "≤" : "<", s), render(upper, s)]))
        case .bigO(let term):
            return AnyView(row([glyph("O", s), render(.parens(term), s)]))
        case .closedSum(_, _, let formula):
            return render(formula, s)
        case .lineFit(let slope, let intercept, let equation, let approximate):
            let mark = approximate ? "≈" : "="
            if let equation {
                return AnyView(row([glyph(Self.mathItalic("y") + "\u{302}", s), relation(mark, s), render(equation, s)]))
            }
            let slopeRow = row([glyph("slope", s), relation(mark, s), render(slope, s)])
            let interceptRow = row([glyph("intercept", s), relation(mark, s), render(intercept, s)])
            if stackedFit {
                return AnyView(VStack(alignment: .leading, spacing: Theme.rowGap) {
                    slopeRow
                    interceptRow
                })
            }
            return AnyView(row([AnyView(slopeRow), comma(s), AnyView(interceptRow)]))
        case .realSet(let set):
            return AnyView(row(set.elements.map { element in
                switch element {
                case .math(let node): return render(node, s)
                case .mark(let mark):
                    return switch mark {
                    case ",": comma(s)
                    case "=": relation(mark, s)
                    case "and", "or":
                        AnyView(render(.filler(mark), s).padding(.horizontal, s * Theme.binarySpace))
                    case "∈", "∖", "∪", "≠", "<", "≤", ">", "≥": binary(mark, s)
                    default: glyph(mark, s)
                    }
                }
            }))
        case .solutions(let name, let approximate, let roots, let compact):
            var views = [AnyView(render(.variable(name), s).foregroundStyle(Theme.ink3)),
                         relation(approximate ? "≈" : "=", s)]
            for (i, root) in (compact.map { [$0] } ?? roots).enumerated() {
                if i > 0 { views.append(comma(s)) }
                views.append(render(root, s))
            }
            return AnyView(row(views))
        case .plusMinus(let center, let magnitude):
            if let center { return AnyView(row([render(center, s), binary("±", s), render(magnitude, s)])) }
            return AnyView(row([glyph("±", s), render(magnitude, s)]))
        case .solutionSet(let name, let complex, let exclusions, let restricted):
            var views = [render(.variable(name), s), binary("∈", s), glyph(complex ? "ℂ" : "ℝ", s)]
            if !exclusions.isEmpty {
                views += [binary("∖", s), glyph("{", s)]
                for (index, exclusion) in exclusions.enumerated() {
                    if index > 0 { views.append(glyph(",", s)) }
                    views.append(render(exclusion, s))
                }
                views.append(glyph("}", s))
            }
            if restricted { views.append(render(.filler(" where defined"), s)) }
            return AnyView(row(views))
        case .plot: return glyph("Plot", s)
        }
    }

    struct Plot: View {
        let curves: [PlotSeries]
        var scale: CGFloat = 1

        private var dash: [[CGFloat]] { [[], [5, 4], [2, 3], [8, 3, 2, 3], [9, 5], [3, 5, 1, 5]] }

        var body: some View {
            let values = curves.flatMap(\.segments).flatMap { $0.map(\.y) }
            let magnitudes = values.map(abs).sorted()
            let extent = magnitudes.isEmpty ? 1 : magnitudes[magnitudes.count * 19 / 20]
            let tick = extent > 0 ? pow(10, ceil(log10(extent / 1.2))) : 1
            let positiveMaximum = tick > 1 && values.allSatisfy { $0 >= 0 } ? values.max() : nil
            VStack(alignment: .leading, spacing: 0) {
                chart(tick, positiveMaximum: positiveMaximum)
                Group {
                    if scale == 1 { legend }
                    else { ScrollView(.horizontal) { legend }.scrollIndicators(.never) }
                }
                .frame(minHeight: Theme.hit).padding(.top, 10).padding(.bottom, Theme.rowInset)
                .accessibilityHidden(true)
            }
            .padding(.leading, Theme.textColumn)
            .padding(.trailing, Theme.barInset)
        }

        private func chart(_ tick: Double, positiveMaximum: Double?) -> some View {
            let ticks = positiveMaximum == nil ? [-tick, tick] : [0, tick]
            let domain = if let positiveMaximum { (-0.08 * tick)...max(1.2 * tick, 1.05 * positiveMaximum) }
                else { (-1.2 * tick)...(1.2 * tick) }
            return Chart {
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
            .chartYScale(domain: domain)
            .chartXAxis {
                AxisMarks(values: [-10, -5, 5, 10]) { mark in
                    AxisGridLine().foregroundStyle(Theme.line)
                    let position = mark.as(Int.self)
                    AxisValueLabel(anchor: position == -10 ? .leading : position == 10 ? .trailing : .center) {
                        if let position { Text(tickLabel(Double(position))).font(.system(size: Theme.hintSize * scale)) }
                    }.foregroundStyle(Theme.ink3)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: ticks) {
                    AxisGridLine().foregroundStyle(Theme.line)
                }
            }
            .chartPlotStyle { $0.clipped() }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let frame = proxy.plotFrame {
                        let plot = geometry[frame]
                        ForEach(ticks, id: \.self) { value in
                            if let y = proxy.position(forY: value) {
                                Text(tickLabel(value))
                                    .font(.system(size: Theme.hintSize * scale))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(Theme.ink3)
                                    .position(x: plot.minX + Theme.barInset + 11 - Theme.textColumn, y: plot.minY + y)
                            }
                        }
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .frame(height: 214 + 40 * (scale - 1))
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(accessibilitySummary)
        }

        var accessibilitySummary: String {
            let lines = curves.enumerated().map { i, curve in
                return InputSyntax(curve.label).spoken + (i == 0 ? ", solid" : ", dashed")
            }
            let variables = Set(curves.map { Reading.plotVariable(in: $0.label[...]) })
            let axis = variables.count == 1 ? variables.first ?? "x" : "the horizontal axis"
            return "Graph of " + lines.joined(separator: "; ") + ", for \(axis) from minus 10 to 10"
        }

        private func tickLabel(_ value: Double) -> String {
            let magnitude = abs(value)
            let locale = Locale(identifier: "en_US_POSIX")
            if magnitude >= 100_000 || magnitude > 0 && magnitude < 0.001 {
                return String(format: "%.0E", locale: locale, value)
                    .replacing(/E([+-])0*(\d+)/) { "E" + ($0.1 == "-" ? "−" : "") + $0.2 }
                    .replacingOccurrences(of: "-", with: "−")
            }
            return value.formatted(.number.grouping(.never).locale(locale)).replacingOccurrences(of: "-", with: "−")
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
                        InputMath(source: curves[i].label, size: Theme.bodySize * scale,
                                  variables: [Reading.plotVariable(in: curves[i].label[...])], compact: true)
                    }
                }
            }
            .foregroundStyle(Theme.ink3)
        }
    }

    private func functionHead(_ name: String, _ size: CGFloat) -> AnyView {
        guard inputLayout, name == "log₁₀" else { return AnyView(glyph(name, size).foregroundStyle(functionInk)) }
        return AnyView(HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("log").font(Theme.math(size)).foregroundStyle(functionInk)
            Text("10").font(Theme.math(size * Theme.scriptScale)).baselineOffset(-size * 0.2)
        }.fixedSize())
    }

    private var rowAlignment: VerticalAlignment { baselineLayout ? .firstTextBaseline : .center }

    static func baselineFromCenter(_ size: CGFloat) -> CGFloat {
        let font = Theme.appKitMath(size)
        return (font.ascender + font.descender) / 2
    }

    private func sumTerms(_ terms: [MathNode], _ s: CGFloat) -> [AnyView] {
        terms.enumerated().map { i, term in
            guard i > 0 else { return render(term, s) }
            if let positive = term.unsignedTerm {
                return AnyView(row([binary("−", s), render(positive.isSum ? .parens(positive) : positive, s)]))
            }
            return AnyView(row([binary("+", s), render(term, s)]))
        }
    }

    private func affineTerms(names: [String], parameters: [String], particular: [MathNode],
                             directions: [[MathNode]], size s: CGFloat) -> [AnyView] {
        var first: [AnyView] = []
        if !names.isEmpty {
            first.append(glyph("(", s))
            for (index, name) in names.enumerated() {
                if index > 0 { first.append(comma(s)) }
                first.append(AnyView(render(.variable(name), s).foregroundStyle(Theme.ink3)))
            }
            first += [glyph(")", s), relation("=", s)]
        }
        first.append(matrix([particular], s))
        return [AnyView(row(first))] + zip(parameters, directions).map { parameter, vector in
            AnyView(row([binary("+", s), glyph(Self.mathItalic("t") + parameter.dropFirst(), s), matrix([vector], s)]))
        }
    }

    func wrappedTerms(width: CGFloat) -> some View {
        let topPadding: CGFloat = if case .continuedFraction = node { size * 0.08 } else { 0 }
        let views = switch node {
        case .affineSolution(let names, let parameters, _, let particular, let directions):
            affineTerms(names: names, parameters: parameters, particular: particular, directions: directions, size: size)
        case .add(let terms): sumTerms(terms, size)
        case .continuedFraction(let fraction): continuedFractionTerms(fraction)
        default: [render(node, size)]
        }
        return TermLines(width: width) {
            ForEach(views.indices, id: \.self) { views[$0] }
        }
        .padding(.top, topPadding)
    }

    private func continuedFractionTerms(_ fraction: ContinuedFractionNotation) -> [AnyView] {
        let last = fraction.terms.count - 1
        var views = fraction.terms.enumerated().map { index, quotient in
            let head = index == 0 ? "[" : ""
            let closes = index == last && !fraction.truncated
            let separator = closes ? "" : index == 0 ? "; " : ", "
            let term = quotient.replacingOccurrences(of: "-", with: "−") + separator
            if let periodStart = fraction.periodStart, index >= periodStart {
                let overline = repeating(head, term, size)
                return closes ? AnyView(row([overline, glyph("]", size)])) : overline
            }
            return glyph(head + term + (closes ? "]" : ""), size)
        }
        if fraction.truncated { views.append(glyph("…]", size)) }
        return views
    }

    func wrappedInput<Trailing: View>(width: CGFloat, @ViewBuilder trailing: () -> Trailing) -> some View {
        let nodes = if case .multiply(let nodes) = node { nodes } else { [node] }
        var parts: [MathNode] = []
        var clause: [MathNode] = []
        for node in nodes {
            let connector: Bool
            switch node {
            case .text(let word), .unit(let word), .variable(let word):
                connector = Words.connectors.contains(word.trimmingCharacters(in: .whitespaces).lowercased())
                    || word == "for"
            default:
                connector = false
            }
            if connector || !clause.isEmpty {
                if connector, !clause.isEmpty {
                    while clause.last == .text(" ") { clause.removeLast() }
                    parts.append(.multiply(clause))
                    clause = [.text(" ")]
                }
                clause.append(node)
            } else {
                parts.append(node)
            }
        }
        if !clause.isEmpty { parts.append(.multiply(clause)) }
        return TermLines(width: width, input: true) {
            ForEach(parts.indices, id: \.self) { index in
                let part = render(parts[index], size)
                ViewThatFits(in: .horizontal) {
                    part
                    ScrollView(.horizontal) { part }
                        .scrollIndicators(.never)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            trailing()
        }
    }

    // Wrap between complete signed terms, keeping fractions, vectors and Big O intact.
    private struct TermLines: Layout {
        let width: CGFloat
        var input = false

        private func frames(_ subviews: Subviews) -> (frames: [CGRect], baseline: CGFloat?) {
            var result: [CGRect] = []
            var baselines: [CGFloat] = []
            var firstBaseline: CGFloat?
            var start = 0
            var x: CGFloat = 0, y: CGFloat = 0, ascent: CGFloat = 0, descent: CGFloat = 0
            func finishLine() {
                for index in start..<result.count {
                    result[index].origin.y += ascent - baselines[index]
                }
                if start == 0, !result.isEmpty { firstBaseline = ascent }
                start = result.count
                y += ascent + descent + Theme.rowGap
                x = 0
                ascent = 0
                descent = 0
            }
            for subview in subviews {
                let ideal = subview.dimensions(in: .unspecified)
                let dimensions = input && ideal.width > width
                    ? subview.dimensions(in: ProposedViewSize(width: width, height: nil)) : ideal
                if x > 0, x + dimensions.width > width { finishLine() }
                let baseline = input ? dimensions[.firstTextBaseline] : dimensions.height / 2
                result.append(CGRect(x: x, y: y, width: dimensions.width, height: dimensions.height))
                baselines.append(baseline)
                ascent = max(ascent, baseline)
                descent = max(descent, dimensions.height - baseline)
                x += dimensions.width
            }
            finishLine()
            return (result, firstBaseline)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let frames = frames(subviews).frames
            return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
        }

        func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                               subviews: Subviews, cache: inout ()) -> CGFloat? {
            guard input, guide == .firstTextBaseline else { return nil }
            return frames(subviews).baseline
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            for (subview, frame) in zip(subviews, frames(subviews).frames) {
                subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                              anchor: .topLeading, proposal: ProposedViewSize(frame.size))
            }
        }
    }

    private func row(_ views: [AnyView]) -> some View {
        HStack(alignment: rowAlignment, spacing: 0) { ForEach(views.indices, id: \.self) { views[$0] } }
    }

    private func glyph(_ text: String, _ s: CGFloat) -> AnyView {
        AnyView(Text(text).font(Theme.math(s)).fixedSize().e2eGlyph(text))
    }

    private func binary(_ op: String, _ s: CGFloat) -> AnyView {
        AnyView(glyph(op, s).padding(.horizontal, s * Theme.binarySpace))
    }

    private static func needsTimes(between left: MathNode, and right: MathNode) -> Bool {
        if case .text("…") = right { return true }
        if case .function("atan2", _, _) = right, left.isNumeral { return true }
        if right.isNumeral {
            if case .power = left { return true }
            return left.isNumeral
        }
        if case .variable(let a) = left, case .variable(let b) = right { return a.count > 1 || b.count > 1 }
        return false
    }

    private func fraction(_ a: MathNode, _ b: MathNode, _ s: CGFloat) -> AnyView {
        if linearFractions { return AnyView(row([render(a, s), glyph("/", s), render(b, s)])) }
        if inlineFractions {
            let script = s * Theme.scriptScale
            return AnyView(row([
                AnyView(render(a, script).offset(y: -s * 0.18)),
                glyph("⁄", s),
                AnyView(render(b, script).offset(y: s * 0.18)),
            ]))
        }
        let inner = max(s * Theme.fractionScale, Theme.hintSize)
        return axisAligned(VStack(alignment: leadingFraction && node == .divide(a, b) ? .leading : .center, spacing: s * 0.08) {
            render(a, inner)
            Rectangle().frame(height: max(Theme.mathRule, s * 0.045))
            render(b, inner)
        }
        .fixedSize()
        .padding(.horizontal, s * 0.08), size: s)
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
            }
            .e2eGlyph(period))]))
    }

    private func comma(_ size: CGFloat) -> AnyView {
        AnyView(glyph(",", size).padding(.trailing, size * Theme.punctuationSpace))
    }

    private func relation(_ sign: String, _ size: CGFloat) -> AnyView {
        AnyView(glyph(sign, size * Theme.relationSize / Theme.answerSize).foregroundStyle(functionInk)
            .padding(.horizontal, size * Theme.relationSpace))
    }

    private func matrix(_ rows: [[MathNode]], _ s: CGFloat, augmentedNames: [String]? = nil) -> AnyView {
        let inner = s * 0.8
        let rhs = (rows.first?.count ?? 1) - 1
        let dividerWidth = s * 0.25
        return axisAligned(Grid(horizontalSpacing: s * 0.6, verticalSpacing: s * 0.58) {
            if let augmentedNames {
                GridRow {
                    if augmentedNames.isEmpty {
                        render(.variable("A"), inner).gridCellColumns(rhs)
                    } else {
                        ForEach(augmentedNames, id: \.self) { render(.variable($0), inner) }
                    }
                    Color.clear.frame(width: dividerWidth, height: 0)
                        .anchorPreference(key: AugmentedDivider.self, value: .center) { $0 }
                    render(.variable("b"), inner)
                }
                .foregroundStyle(Theme.ink3)
            }
            ForEach(rows.indices, id: \.self) { r in
                GridRow {
                    ForEach(rows[r].indices, id: \.self) { c in
                        if augmentedNames != nil, c == rhs { Color.clear.frame(width: dividerWidth, height: 0) }
                        render(rows[r][c], inner)
                    }
                }
            }
        }
        .padding(.horizontal, s * 0.3)
        .padding(.vertical, s * 0.1)
        .overlayPreferenceValue(AugmentedDivider.self) { anchor in
            if let anchor {
                GeometryReader { proxy in
                    Rectangle().fill(Theme.ink3)
                        .frame(width: Theme.mathRule)
                        .position(x: proxy[anchor].x, y: proxy.size.height / 2)
                }
            }
        }
        .overlay { Brackets(weight: max(Theme.mathRule, s * 0.045)) }
        .fixedSize(), size: s)
    }

    private func axisAligned(_ view: some View, size: CGFloat) -> AnyView {
        guard baselineLayout else { return AnyView(view) }
        let offset = Self.baselineFromCenter(size)
        return AnyView(view.alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + offset })
    }

    /// Digit grouping: thin spaces in threes, only from five digits up (242 199 768, but 1471).
    static func grouped(_ numeral: String) -> String {
        let sign = numeral.hasPrefix("−") ? "−" : ""
        let body = numeral.dropFirst(sign.count)
        let integer = body.prefix { $0.isASCII && $0.isNumber }
        let count = integer.count
        guard count >= 5 else { return numeral }
        var out = ""
        for (i, digit) in integer.enumerated() {
            if i > 0 && (count - i) % 3 == 0 { out.append("\u{2009}") }
            out.append(digit)
        }
        return sign + out + body.dropFirst(count)
    }

    /// Single Latin letters in math italic (𝑥, 𝑦, ℎ), as TeX sets variables; everything else upright.
    static func mathItalic(_ name: String) -> String {
        guard name.utf8.count == 1, let scalar = name.unicodeScalars.first, scalar.properties.isAlphabetic else { return name }
        if scalar == "h" { return "ℎ" }
        let base: UInt32 = scalar.value >= 97 ? 0x1D44E - 97 : 0x1D434 - 65
        return Unicode.Scalar(base + scalar.value).map { String($0) } ?? name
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

private struct AugmentedDivider: PreferenceKey {
    static var defaultValue: Anchor<CGPoint>? { nil }

    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) {
        value = value ?? nextValue()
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
