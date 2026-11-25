import SwiftUI

/// Draws a MathNode as typeset math: stacked fractions, radicals, raised exponents, library names in purple.
/// Spacing follows TeX: medium space around binary operators, none for implicit multiplication.
struct MathView: View {
    let node: MathNode
    var size: CGFloat = 30

    var body: some View { render(node, size) }

    private func render(_ node: MathNode, _ s: CGFloat) -> AnyView {
        switch node {
        case .number(let v):
            if let slash = v.firstIndex(of: "/") {
                return fraction(.number(String(v[..<slash])), .number(String(v[v.index(after: slash)...])), s)
            }
            if let bar = v.firstIndex(of: "¯") { return repeating(String(v[..<bar]), String(v[v.index(after: bar)...]), s) }
            return glyph(Self.grouped(v), s)
        case .variable(let v): return glyph(Self.mathItalic(v), s)
        case .unit(let v): return AnyView(glyph(v, s).padding(.leading, s * 0.1667))
        case .text(let v): return glyph(v, s)
        case .parens(let inner): return AnyView(row([glyph("(", s), render(inner, s), glyph(")", s)]))
        case .negate(let inner): return AnyView(row([glyph("−", s), render(inner.isSum ? .parens(inner) : inner, s)]))
        case .divide(let a, let b): return fraction(a, b, s)
        case .power(let base, let exponent):
            return AnyView(row([render(base.isAtom ? base : .parens(base), s),
                                AnyView(render(exponent, s * 0.7).alignmentGuide(VerticalAlignment.center) { $0[.bottom] })]))
        case .add(let terms):
            return AnyView(row(terms.enumerated().map { i, term in
                guard i > 0 else { return render(term, s) }
                switch term {
                case .negate(let inner): return AnyView(row([binary("−", s), render(inner.isSum ? .parens(inner) : inner, s)]))
                case .number(let v) where v.hasPrefix("−"): return AnyView(row([binary("−", s), render(.number(String(v.dropFirst())), s)]))
                default: return AnyView(row([binary("+", s), render(term, s)]))
                }
            }))
        case .multiply(let factors):
            var views: [AnyView] = []
            for (i, factor) in factors.enumerated() {
                if i > 0, factors[i - 1].isNumeral, factor.isNumeral { views.append(binary("·", s)) }
                views.append(render(factor.isSum ? .parens(factor) : factor, s))
            }
            return AnyView(row(views))
        case .function(let name, let args):
            if name == "√" || name == "sqrt", args.count == 1 { return radical(args[0], s) }
            if name == "abs", args.count == 1 { return AnyView(row([glyph("|", s), render(args[0], s), glyph("|", s)])) }
            var views = [AnyView(glyph(name, s).foregroundStyle(Theme.fnc)), glyph("(", s)]
            for (i, arg) in args.enumerated() {
                if i > 0 { views.append(AnyView(glyph(",", s).padding(.trailing, s * 0.1667))) }
                views.append(render(arg, s))
            }
            views.append(glyph(")", s))
            return AnyView(row(views))
        case .vector(let items):
            let rows = items.map { item -> [MathNode] in if case .vector(let cells) = item { cells } else { [item] } }
            return matrix(rows, s)
        }
    }

    private func row(_ views: [AnyView]) -> some View {
        HStack(alignment: .center, spacing: 0) { ForEach(views.indices, id: \.self) { views[$0] } }
    }

    private func glyph(_ text: String, _ s: CGFloat) -> AnyView {
        AnyView(Text(text).font(Theme.math(s)).fixedSize())
    }

    private func binary(_ op: String, _ s: CGFloat) -> AnyView {
        AnyView(glyph(op, s).padding(.horizontal, s * 0.2222))
    }

    private func fraction(_ a: MathNode, _ b: MathNode, _ s: CGFloat) -> AnyView {
        let inner = max(s * 0.62, 11)
        return AnyView(VStack(spacing: s * 0.08) {
            render(a, inner)
            Rectangle().frame(height: max(1, s * 0.045))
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
            .overlay { RadicalSign(hook: hook).stroke(style: StrokeStyle(lineWidth: max(1, s * 0.053), lineCap: .round, lineJoin: .round)) }
            .fixedSize())
    }

    /// A repeating decimal: the period under a bar just above the digits (0.476190 with 476190 barred).
    private func repeating(_ head: String, _ period: String, _ s: CGFloat) -> AnyView {
        AnyView(row([glyph(head, s), AnyView(Text(period).font(Theme.math(s)).fixedSize()
            .overlay(alignment: Alignment(horizontal: .center, vertical: .firstTextBaseline)) {
                Rectangle().frame(height: max(1, s * 0.045)).alignmentGuide(.firstTextBaseline) { $0[.bottom] + s * 0.76 }
            })]))
    }

    private func matrix(_ rows: [[MathNode]], _ s: CGFloat) -> AnyView {
        let inner = s * 0.8
        return AnyView(Grid(horizontalSpacing: s * 0.6, verticalSpacing: s * 0.15) {
            ForEach(rows.indices, id: \.self) { r in
                GridRow { ForEach(rows[r].indices, id: \.self) { c in render(rows[r][c], inner) } }
            }
        }
        .padding(.horizontal, s * 0.3)
        .padding(.vertical, s * 0.1)
        .overlay { Brackets(weight: max(1, s * 0.045)) }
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
