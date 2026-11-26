import Foundation

/// The forms an answer can be shown and copied in. Raw values 0–5 are the engine's; LaTeX and Code are written here from the exact tree.
enum AnswerForm: Int, CaseIterable {
    case exact, decimal, hex, binary, factors, scientific, latex, code, base

    static let result: [AnswerForm] = [.exact, .decimal, .latex, .code]
    static let integer: [AnswerForm] = [.exact, .hex, .binary, .factors]   // Scientific joins them when the number is long

    var title: String { ["Exact", "Decimal", "Hex", "Binary", "Factors", "Scientific", "LaTeX", "Code", "Base"][rawValue] }
    var isCode: Bool { self == .latex || self == .code }
}

extension MathNode {
    /// TeX source: 2\sqrt{2} + \frac{1}{3}.
    var latex: String {
        switch self {
        case .number(let v):
            let v = Self.plain(v)
            guard let slash = v.firstIndex(of: "/") else { return Self.texNumber(v) }
            let sign = v.hasPrefix("-") ? "-" : ""
            return sign + "\\frac{\(Self.texNumber(String(v[v.index(v.startIndex, offsetBy: sign.count)..<slash])))}{\(Self.texNumber(String(v[v.index(after: slash)...])))}"
        case .variable(let v): return ["π": "\\pi", "∞": "\\infty"][v] ?? v
        case .unit(let v): return "\\,\\mathrm{\(v)}"
        case .text(let v): return Self.plain(v)
        case .add(let terms): return Self.signed(terms.map(\.latex))
        case .multiply(let factors):
            var out = ""
            for (i, factor) in factors.enumerated() {
                let next = factor.isSum ? "\\left(\(factor.latex)\\right)" : factor.latex
                if i > 0, factors[i - 1].isNumeral, factor.isNumeral { out += " \\cdot " }
                else if let last = out.last, last.isLetter, next.first?.isLetter == true { out += " " }
                out += next
            }
            return out
        case .divide(let a, let b): return "\\frac{\(a.latex)}{\(b.latex)}"
        case .power(let base, let exponent): return (base.isAtom ? base.latex : "\\left(\(base.latex)\\right)") + "^{\(exponent.latex)}"
        case .negate(let x): return "-" + (x.isSum ? "\\left(\(x.latex)\\right)" : x.latex)
        case .function(let name, let args):
            if name == "√" || name == "sqrt", args.count == 1 { return "\\sqrt{\(args[0].latex)}" }
            if name == "abs", args.count == 1 { return "\\left|\(args[0].latex)\\right|" }
            let tex = ["asin": "arcsin", "acos": "arccos", "atan": "arctan"][name] ?? name
            let known: Set = ["sin", "cos", "tan", "sec", "csc", "cot", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh",
                              "ln", "log", "exp", "min", "max", "gcd", "det"]
            let head = known.contains(tex) ? "\\" + tex : "\\operatorname{\(tex)}"
            return head + "\\left(" + args.map(\.latex).joined(separator: ", ") + "\\right)"
        case .vector(let items):
            let rows = items.map { item in
                if case .vector(let cells) = item { cells.map(\.latex).joined(separator: " & ") } else { item.latex }
            }
            return "\\begin{bmatrix} " + rows.joined(separator: " \\\\ ") + " \\end{bmatrix}"
        case .solutions(let name, let approximate, let roots):
            return name + (approximate ? " \\approx " : " = ") + roots.map(\.latex).joined(separator: ", ")
        case .plot: return ""
        case .parens(let x): return "\\left(\(x.latex)\\right)"
        }
    }

    func code(_ language: CodeLanguage) -> String? { source(.code(language)) }

    func exactCopy(_ style: ExactCopy) -> String? { source(style == .plain ? .plain : .unicode) }

    private enum SourceStyle: Equatable {
        case plain, unicode, code(CodeLanguage)

        var floatingPoint: Bool { self == .code(.cpp) || self == .code(.swift) }
        var isCode: Bool { if case .code = self { true } else { false } }

        func function(_ name: String) -> String? {
            let name = name == "√" ? "sqrt" : name
            switch self {
            case .plain, .unicode: return name
            case .code(let language):
                let math: Set = ["sqrt", "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh",
                                 "log", "log2", "log10", "exp", "floor", "ceil", "gamma", "erf"]
                let prefix = switch language {
                case .python: "math."
                case .cpp: "std::"
                case .swift: "Foundation."
                }
                if name == "ln" { return prefix + "log" }
                if name == "gamma", language != .python { return prefix + "tgamma" }
                if math.contains(name) { return prefix + name }
                if ["abs", "min", "max"].contains(name) {
                    return language == .cpp ? prefix + name : name
                }
                if name == "round" { return language == .python ? name : prefix + name }
                if language == .python, ["factorial", "gcd", "lcm"].contains(name) { return prefix + name }
                return nil
            }
        }
    }

    private static func scientificParts(_ text: String) -> (Substring, Substring)? {
        text.wholeMatch(of: /(-?\d+(?:\.\d+)?)[Ee]([+-]?\d+)/).map { ($0.1, $0.2) }
    }

    private static func texNumber(_ text: String) -> String {
        guard let (value, exponent) = scientificParts(text) else { return text }
        return "\(value) \\times 10^{\(exponent)}"
    }

    private func source(_ style: SourceStyle) -> String? {
        func list(_ nodes: [MathNode], wrap: (MathNode) -> Bool = { _ in false }) -> [String]? {
            let parts = nodes.compactMap { operand($0, wrap: wrap($0)) }
            return parts.count == nodes.count ? parts : nil
        }
        func operand(_ node: MathNode, wrap: Bool) -> String? {
            node.source(style).map { wrap ? "(\($0))" : $0 }
        }

        switch self {
        case .number(let value):
            let n = Self.plain(value).replacing(/\s*∕\s*/) { _ in "/" }
            if let fraction = n.wholeMatch(of: #/(-?)([0-9]+)/([0-9]+)/#) {
                return MathNode.divide(.number(String(fraction.2)), .number(String(fraction.3)))
                    .source(style).map { (fraction.1.isEmpty ? "" : style == .unicode ? "−" : "-") + $0 }
            }
            let unsigned = String(n.drop(while: { "+-".contains($0) }))
            if unsigned == "∞" || unsigned == "i" {
                if style == .unicode { return value }
                let negative = n.hasPrefix("-")
                let node = MathNode.variable(unsigned)
                return (negative ? MathNode.negate(node) : node).source(style)
            }
            guard style.isCode else { return style == .unicode ? value : n }
            if style == .code(.python), let scientific = Self.scientificParts(n), !scientific.0.contains("."),
               let power = Int(scientific.1), power >= 0 {
                return scientific.0 == "1" ? "10**\(power)" : "(\(scientific.0)*10**\(power))"
            }
            guard n.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?/) != nil else { return nil }
            return style.floatingPoint && n.wholeMatch(of: /-?[0-9]+/) != nil ? n + ".0" : n
        case .variable(let v):
            switch style {
            case .plain: return ["π": "pi", "∞": "inf"][v] ?? v
            case .unicode: return v
            case .code(let lang):
                let constants: [String: String] = switch lang {
                case .python: ["π": "math.pi", "e": "math.e", "i": "1j", "∞": "math.inf"]
                case .cpp: ["π": "std::numbers::pi", "e": "std::numbers::e", "∞": "std::numeric_limits<double>::infinity()"]
                case .swift: ["π": "Double.pi", "e": "Foundation.exp(1.0)", "∞": "Double.infinity"]
                }
                if let constant = constants[v] { return constant }
                return v == "i" || v.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) == nil ? nil : v
            }
        case .unit(let value):
            return style.isCode ? nil : style == .plain ? Self.plain(value) : value
        case .text("…") where !style.isCode: return style == .plain ? "..." : "…"
        case .text, .plot: return nil
        case .add(let terms):
            return list(terms).map(Self.signed)
        case .multiply(let factors):
            if style.isCode { return list(factors, wrap: \.needsProductParens)?.joined(separator: "*") }
            var result = ""
            for (index, factor) in factors.enumerated() {
                if let unit = factor.unitExpression {
                    guard let part = unit.source(style) else { return nil }
                    result += (result.isEmpty || part.hasPrefix("°") ? "" : " ") + part
                } else {
                    let quantity = factors.dropFirst(index + 1).first?.unitExpression != nil
                    guard let part = operand(factor, wrap: factor.isSum || (!quantity && factor.needsProductParens)) else { return nil }
                    if !result.isEmpty, !(style == .unicode && factors[index - 1].isNumeral && part.hasPrefix("√")) {
                        result += style == .unicode ? " · " : "*"
                    }
                    result += part
                }
            }
            return result
        case .divide(let a, let b):
            if style == .unicode, case .number(let n) = a, case .number(let d) = b,
               let fraction = Self.vulgarFractions[n + "/" + d] { return fraction }
            guard let numerator = operand(a, wrap: a.needsProductParens),
                  let denominator = operand(b, wrap: !b.isAtom) else { return nil }
            // Integer denominators of this size can underflow under Python's true division.
            if style == .code(.python), case .number(let n) = b,
               ((Self.scientificParts(Self.plain(n)).flatMap { Int($0.1) } ?? 0) > 308
                || n.count > 308 && n.allSatisfy(\.isNumber)) {
                return "__import__(\"fractions\").Fraction(\(numerator), \(denominator))"
            }
            let slash = style == .unicode && unitExpression == nil ? "⁄" : "/"
            return numerator + slash + denominator
        case .power(let base, let exponent):
            guard let a = operand(base, wrap: !base.isAtom), let b = operand(exponent, wrap: !exponent.isAtom) else { return nil }
            switch style {
            case .plain: return a + "^" + b
            case .unicode:
                let digits = Dictionary(uniqueKeysWithValues: zip("0123456789−-", "⁰¹²³⁴⁵⁶⁷⁸⁹⁻⁻"))
                if let n = exponent.source(style), n.allSatisfy({ digits[$0] != nil }) {
                    return a + String(n.compactMap { digits[$0] })
                }
                return a + "^" + b
            case .code(.python): return a + "**" + b
            case .code(.cpp): return "std::pow(\(a), \(b))"
            case .code(.swift): return "Foundation.pow(\(a), \(b))"
            }
        case .negate(let x): return operand(x, wrap: x.isSum).map { (style == .unicode ? "−" : "-") + $0 }
        case .function(let name, let args):
            if style == .unicode, ["√", "sqrt"].contains(name), let value = args.first, args.count == 1 {
                return operand(value, wrap: !value.isAtom).map { "√" + $0 }
            }
            guard let call = style.function(name), let arguments = list(args) else { return nil }
            return call + "(" + arguments.joined(separator: ", ") + ")"
        case .solutions(let name, let approximate, let roots) where !style.isCode:
            return list(roots).map { name + (approximate ? " ≈ " : " = ") + $0.joined(separator: ", ") }
        case .vector(let items), .solutions(_, _, let items):
            guard let parts = list(items) else { return nil }
            if style == .code(.cpp) { return "std::vector{" + parts.joined(separator: ", ") + "}" }
            return "[" + parts.joined(separator: ", ") + "]"
        case .parens(let x):
            return operand(x, wrap: true)
        }
    }

    private var unitExpression: MathNode? {
        switch self {
        case .unit: self
        case .power(let base, _) where base.unitExpression != nil: self
        case .divide(let a, let b) where a.unitExpression != nil && b.unitExpression != nil: self
        case .parens(let content): content.unitExpression
        default: nil
        }
    }

    private var needsProductParens: Bool {
        switch self {
        case .add, .divide: true
        case .number(let n): n.contains("/") || n.contains("∕")
        default: false
        }
    }

    private static let vulgarFractions = [
        "1/2": "½", "1/3": "⅓", "2/3": "⅔", "1/4": "¼", "3/4": "¾", "1/5": "⅕",
        "2/5": "⅖", "3/5": "⅗", "4/5": "⅘", "1/6": "⅙", "5/6": "⅚", "1/7": "⅐",
        "1/8": "⅛", "3/8": "⅜", "5/8": "⅝", "7/8": "⅞", "1/9": "⅑", "1/10": "⅒",
    ]

    /// Terms joined with + and −, a leading minus turned into the operator.
    private static func signed(_ terms: [String]) -> String {
        terms.enumerated().map { i, t in
            i == 0 ? t : t.hasPrefix("−") ? " − " + t.dropFirst() : t.hasPrefix("-") ? " - " + t.dropFirst() : " + " + t
        }.joined()
    }

    /// Plain ASCII digits: no thin-space grouping, a hyphen for the minus sign.
    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2009}", with: "").replacingOccurrences(of: "−", with: "-")
    }
}
