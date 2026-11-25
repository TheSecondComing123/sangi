import Foundation

/// The forms an answer can be shown and copied in. Raw values 0–4 are the engine's; LaTeX and Code are written here from the exact tree.
enum AnswerForm: Int {
    case exact, decimal, hex, binary, factors, latex, code

    static let result: [AnswerForm] = [.exact, .decimal, .latex, .code]
    static let integer: [AnswerForm] = [.exact, .hex, .binary, .factors]

    var title: String { ["Exact", "Decimal", "Hex", "Binary", "Factors", "LaTeX", "Code"][rawValue] }
    var isCode: Bool { self == .latex || self == .code }
}

extension MathNode {
    /// TeX source: 2\sqrt{2} + \frac{1}{3}.
    var latex: String {
        switch self {
        case .number(let v):
            let v = Self.plain(v)
            guard let slash = v.firstIndex(of: "/") else { return v }
            let sign = v.hasPrefix("-") ? "-" : ""
            return sign + "\\frac{\(v[v.index(v.startIndex, offsetBy: sign.count)..<slash])}{\(v[v.index(after: slash)...])}"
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
        case .parens(let x): return "\\left(\(x.latex)\\right)"
        }
    }

    /// Python source: 2*math.sqrt(2) + 1/3.
    var python: String {
        switch self {
        case .number(let v): return Self.plain(v)
        case .variable(let v): return ["π": "math.pi", "e": "math.e", "i": "1j", "∞": "math.inf"][v] ?? v
        case .unit(let v), .text(let v): return Self.plain(v)
        case .add(let terms): return Self.signed(terms.map(\.python))
        case .multiply(let factors): return factors.map(\.pyFactor).joined(separator: "*")
        case .divide(let a, let b): return a.pyFactor + "/" + b.pyOperand
        case .power(let base, let exponent): return base.pyOperand + "**" + exponent.pyOperand
        case .negate(let x): return "-" + x.pyFactor
        case .function(let name, let args):
            let call = ["√": "math.sqrt", "sqrt": "math.sqrt", "abs": "abs", "ln": "math.log", "round": "round",
                        "min": "min", "max": "max"][name] ?? "math.\(name)"
            return call + "(" + args.map(\.python).joined(separator: ", ") + ")"
        case .vector(let items): return "[" + items.map(\.python).joined(separator: ", ") + "]"
        case .parens(let x): return "(" + x.python + ")"
        }
    }

    private var pyFactor: String { isSum ? "(\(python))" : python }
    private var pyOperand: String { isAtom ? python : "(\(python))" }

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
