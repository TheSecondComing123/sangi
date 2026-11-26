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

    /// Python source: 2*math.sqrt(2) + 1/3.
    var python: String? {
        switch self {
        case .number(let v):
            let n = Self.plain(v).replacingOccurrences(of: " ∕ ", with: "/")
            if let constant = ["∞": "math.inf", "-∞": "-math.inf", "i": "1j", "-i": "-1j"][n] { return constant }
            if let scientific = Self.scientificParts(n), !scientific.0.contains("."),
               let power = Int(scientific.1), power >= 0 {
                return scientific.0 == "1" ? "10**\(power)" : "(\(scientific.0)*10**\(power))"
            }
            return n.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+|\/[0-9]+|(?:\.[0-9]+)?[Ee][+-]?[0-9]+)?/) == nil ? nil : n
        case .variable(let v):
            if let constant = ["π": "math.pi", "e": "math.e", "i": "1j", "∞": "math.inf"][v] { return constant }
            return v.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) == nil ? nil : v
        case .unit, .text, .plot: return nil
        case .add(let terms): return Self.pythonList(terms).map(Self.signed)
        case .multiply(let factors): return Self.pythonList(factors, asFactors: true)?.joined(separator: "*")
        case .divide(let a, let b):
            guard let numerator = a.pyFactor, let denominator = b.pyOperand else { return nil }
            // Integer denominators of this size can underflow under Python's true division.
            if case .number(let n) = b,
               ((Self.scientificParts(Self.plain(n)).flatMap { Int($0.1) } ?? 0) > 308
                || n.count > 308 && n.allSatisfy(\.isNumber)) {
                return "__import__(\"fractions\").Fraction(\(numerator), \(denominator))"
            }
            return numerator + "/" + denominator
        case .power(let base, let exponent):
            guard let a = base.pyOperand, let b = exponent.pyOperand else { return nil }
            return a + "**" + b
        case .negate(let x): return x.pyOperand.map { "-" + $0 }
        case .function(let name, let args):
            let call: String
            switch name {
            case "√", "sqrt": call = "math.sqrt"
            case "ln": call = "math.log"
            case "abs", "round", "min", "max": call = name
            case "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh", "log", "log2", "log10",
                 "exp", "floor", "ceil", "gamma", "erf", "factorial", "gcd", "lcm": call = "math.\(name)"
            default: return nil
            }
            return Self.pythonList(args).map { call + "(" + $0.joined(separator: ", ") + ")" }
        case .vector(let items): return Self.pythonList(items).map { "[" + $0.joined(separator: ", ") + "]" }
        case .solutions(_, _, let roots): return Self.pythonList(roots).map { "[" + $0.joined(separator: ", ") + "]" }
        case .parens(let x): return x.python.map { "(" + $0 + ")" }
        }
    }

    private static func scientificParts(_ text: String) -> (Substring, Substring)? {
        text.wholeMatch(of: /(-?\d+(?:\.\d+)?)[Ee]([+-]?\d+)/).map { ($0.1, $0.2) }
    }

    private static func texNumber(_ text: String) -> String {
        guard let (value, exponent) = scientificParts(text) else { return text }
        return "\(value) \\times 10^{\(exponent)}"
    }

    private static func pythonList(_ nodes: [MathNode], asFactors: Bool = false) -> [String]? {
        let parts = nodes.compactMap { asFactors ? $0.pyFactor : $0.python }
        return parts.count == nodes.count ? parts : nil
    }

    private var pyFactor: String? { python.map { isSum ? "(\($0))" : $0 } }
    private var pyOperand: String? { python.map { isAtom ? $0 : "(\($0))" } }

    /// Terms joined with + and −, a leading minus turned into the operator.
    private static func signed(_ terms: [String]) -> String {
        terms.enumerated().map { i, t in
            i == 0 ? t : t.hasPrefix("-") ? " - " + t.dropFirst() : " + " + t
        }.joined()
    }

    /// Plain ASCII digits: no thin-space grouping, a hyphen for the minus sign.
    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2009}", with: "").replacingOccurrences(of: "−", with: "-")
    }
}
