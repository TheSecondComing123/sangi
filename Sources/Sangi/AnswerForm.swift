import CQalc
import Foundation

/// The forms an answer can be shown and copied in. Raw values 0–5 are the engine's; LaTeX and Code are written here from the exact tree.
enum AnswerForm: Int, CaseIterable {
    case exact, decimal, hex, binary, factors, scientific, latex, code, base
    case combined, factored, expanded, partialFractions, division
    case octal, roman, fraction, mixed, percent, engineering
    case boolean, number, bezout, tuple, congruence, pair, list
    case radians, degrees, turns, rectangular, polar, exponential
    case rref, basis, residues, solutions, augmentedRREF
    case coefficients, vertex, horner, collected, intervals, inequality, binaryWidth
    case expandedTrig, powerReduced, expandedLogs, condensed, denested, series, dms, mixedUnits
    case date, isoDate, weekday, duration, durationUnit, utc, offset, epoch
    case equation, continuedFraction, weeksDays, calendarHours

    static let result: [AnswerForm] = [.exact, .decimal, .latex, .code]
    static let complex: [AnswerForm] = [.rectangular, .polar, .exponential, .decimal, .latex, .code]
    static let integer: [AnswerForm] = [.exact, .hex, .binary, .factors]   // Scientific joins them when the number is long

    var id: FormID {
        [.exact, .decimal, .hex, .binary, .factored, .scientific, .latex, .code, .base,
         .combined, .factored, .expanded, .partialFractions, .longDivision, .octal, .roman, .fraction,
         .mixed, .percent, .engineering, .boolean, .number, .bezout, .tuple, .congruence, .pair, .list, .radians, .degrees, .turns, .rectangular, .polar, .exponential, .rref, .basis, .residues, .solutions, .augmentedRREF, .coefficients,
         .vertex, .horner, .collected, .intervals, .inequality, .binaryWidth,
         .expandedTrig, .powerReduced, .expandedLogs, .condensed, .denested, .series, .dms, .mixedUnits,
         .date, .isoDate, .weekday, .duration, .durationUnit, .utc, .offset, .epoch, .equation, .continuedFraction, .weeksDays, .calendarHours][rawValue]
    }

    var title: String { id.label }

    init?(idOrLegacyAlias name: String) {
        switch name.lowercased() {
        case "factors": self = .factors
        case "factored": self = .factored
        case "partialfractions", "partial fractions": self = .partialFractions
        case "division": self = .division
        case let key:
            guard let id = Words.formID(key), let form = Self.allCases.first(where: { $0.id == id }) else { return nil }
            self = form
        }
    }
    var isCode: Bool { self == .latex || self == .code }
    var isNumberView: Bool { self == .mixed || self == .percent || self == .engineering || self == .continuedFraction }
    var isIntegerView: Bool { (Self.boolean.rawValue...Self.list.rawValue).contains(rawValue) }
    var isLegacyPolynomial: Bool { (Self.combined.rawValue...Self.division.rawValue).contains(rawValue) }
    var isPolynomial: Bool { isLegacyPolynomial || id.isPolynomialView }
    var isRewrite: Bool { id.isNamedRewrite || self == .expanded }
    var isRadix: Bool { self == .octal || self == .roman || self == .base }

    var phrase: String { "as " + Words.byID[id]!.canonical }

    static func conditionedLatex(_ text: String) -> String {
        text.replacingOccurrences(of: " + ", with: "+").replacingOccurrences(of: " - ", with: "-")
    }

    static func conditionSuffix(_ conditions: [Condition], form: FormID) -> String {
        let restrictions = conditions.filter { $0.predicate.kind != .integerAtLeast }
        guard !restrictions.isEmpty, form != .code else { return "" }
        let text = restrictions.map(\.text).joined(separator: ", ")
        if form == .latex {
            let tex = text.replacingOccurrences(of: "≠", with: #"\neq"#)
                .replacingOccurrences(of: "−", with: "-")
            return #" \quad ("# + tex + ")"
        }
        return "  (" + text + ")"
    }
}

extension MathNode {
    /// TeX source: 2\sqrt{2} + \frac{1}{3}.
    var latex: String {
        switch self {
        case .number(let v):
            let v = Self.plain(v).replacing(/\s*∕\s*/) { _ in "/" }
            guard let slash = v.firstIndex(of: "/") else { return Self.texNumber(v) }
            let sign = v.hasPrefix("-") ? "-" : ""
            return sign + "\\frac{\(Self.texNumber(String(v[v.index(v.startIndex, offsetBy: sign.count)..<slash])))}{\(Self.texNumber(String(v[v.index(after: slash)...])))}"
        case .variable(let v): return ["π": "\\pi", "∞": "\\infty"][v] ?? v
        case .formalVariable(let name):
            return ["λ": "\\lambda", "π": "\\pi"][name] ?? Self.affineLatexName(name)
        case .coefficients(let items):
            return "\\left[" + items.map(\.latex).joined(separator: ", ") + "\\right]"
        case .unit("′"): return "^{\\prime}"
        case .unit("″"): return "^{\\prime\\prime}"
        case .unit(let v): return v == "°" ? "^{\\circ}" : "\\,\\mathrm{\(v)}"
        case .temporal(let v, _), .text(let v), .formWord(let v), .filler(let v): return Self.plain(v)
        case .integerResult(let result): return Self.plain(result.text())
        case .add(let terms): return Self.signed(terms.map(\.latex))
        case .horner(let start, let steps):
            var output = String(repeating: #"\left("#, count: steps.count) + start.latex
            for step in steps {
                output += #"\right)"# + step.factor.latex
                if let offset = step.offset { output += Self.signed(["", offset.latex]) }
            }
            return output
        case .multiply(let factors):
            if factors.last == .unit("°"), factors.count > 1 {
                let magnitude = factors.count == 2 ? factors[0] : .multiply(Array(factors.dropLast()))
                return "{\(magnitude.latex)}^{\\circ}"
            }
            var out = ""
            for (i, factor) in factors.enumerated() {
                let next = factor.isSum ? "\\left(\(factor.latex)\\right)" : factor.latex
                if i > 0, factors[i - 1].isNumeral {
                    if factor.isNumeral { out += " \\cdot " }
                    if case .function("atan2", _, _) = factor { out += " \\cdot " }
                }
                else if let last = out.last, last.isLetter, next.first?.isLetter == true { out += " " }
                out += next
            }
            return out
        case .divide(let a, let b): return "\\frac{\(a.latex)}{\(b.latex)}"
        case .unitParts(let parts, let negative):
            return (negative ? "-" : "") + parts.map(\.latex).joined(separator: #"\;"#)
        case .mixed(let whole, let fraction): return whole.latex + #"\,"# + fraction.latex
        case .complexPhase(let magnitude, let phase, let notation):
            if notation == .exponential { return Self.euler(magnitude, phase).latex }
            return magnitude.latex + #"\angle "# + Self.polarAngle(phase, notation).latex
        case .power(let base, let exponent): return (base.isAtom ? base.latex : "\\left(\(base.latex)\\right)") + "^{\(exponent.latex)}"
        case .negate(let x): return "-" + (x.isSum ? "\\left(\(x.latex)\\right)" : x.latex)
        case .function(let name, let args, let angle):
            if name == "√" || name == "sqrt", args.count == 1 { return "\\sqrt{\(args[0].latex)}" }
            if name == "abs", args.count == 1 { return "\\left|\(args[0].latex)\\right|" }
            let tex = ["asin": "arcsin", "acos": "arccos", "atan": "arctan"][name] ?? name
            let known: Set = ["sin", "cos", "tan", "sec", "csc", "cot", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh",
                              "ln", "log", "exp", "min", "max", "gcd", "det"]
            let head = known.contains(tex) ? "\\" + tex : "\\operatorname{\(tex)}"
            if args.isEmpty { return head }
            let arguments = angle == .degrees ? args.map { "{\($0.latex)}^{\\circ}" } : args.map(\.latex)
            return head + "\\left(" + arguments.joined(separator: ", ") + "\\right)"
        case .echelon(let matrix): return matrix.latex
        case .augmentedRREF(let names, let rows):
            guard let columns = rows.first?.count else { return "" }
            let header = names.isEmpty
                ? "\\multicolumn{\(columns - 1)}{c|}{A}"
                : names.map(Self.affineLatexName).joined(separator: " & ")
            let body = rows.map { $0.map(\.latex).joined(separator: " & ") }.joined(separator: " \\\\ ")
            return "\\left[\\begin{array}{\(String(repeating: "r", count: columns - 1))|r} "
                + header + " & b \\\\ " + body + " \\end{array}\\right]"
        case .affineSolution(let names, let parameters, let complex, let particular, let directions):
            let names = names.map(Self.affineLatexName)
            if parameters.isEmpty, !names.isEmpty {
                return zip(names, particular).map { "\($0) = \($1.latex)" }.joined(separator: ", ")
            }
            let lhs = names.isEmpty ? "" : "\\left(" + names.joined(separator: ", ") + "\\right) = "
            let terms = [MathNode.vector(particular).latex] + zip(parameters, directions).map {
                Self.affineLatexName($0) + MathNode.vector($1).latex
            }
            let domain = parameters.isEmpty ? "" : " \\quad " + parameters.map(Self.affineLatexName).joined(separator: ", ")
                + (complex ? " \\in \\mathbb{C}" : " \\in \\mathbb{R}")
            return lhs + terms.joined(separator: " + ") + domain
        case .basis(let matrix, let dimension):
            if matrix == .vector([]) { return #"\{0\}\quad\text{(ambient dimension \#(dimension))}"# }
            return matrix.latex
        case .vector(let items):
            let rows = Self.rows(of: items).map { $0.map(\.latex).joined(separator: " & ") }
            return "\\begin{bmatrix} " + rows.joined(separator: " \\\\ ") + " \\end{bmatrix}"
        case .interval(let name, let lower, let upper, let closedLower, let closedUpper):
            return lower.latex + (closedLower ? " \\le " : " < ") + name
                + (closedUpper ? " \\le " : " < ") + upper.latex
        case .bigO(let term): return #"\mathrm{O}\left("# + term.latex + #"\right)"#
        case .continuedFraction(let fraction):
            let period = fraction.period.isEmpty ? "" : "\\overline{" + fraction.period + "}"
            return "\\left[" + fraction.prefix + period + "\\right]"
        case .closedSum(let name, let lower, let formula):
            return #"\begin{cases} "# + formula.latex + " & " + name + #" \ge "# + lower +
                #" \\ 0 & "# + name + " < " + lower + #" \end{cases} \quad "# + name + #" \in \mathbb{Z}"#
        case .lineFit(let slope, let intercept, let equation, let approximate):
            let mark = approximate ? #" \approx "# : " = "
            if let equation { return #"\hat{y}"# + mark + equation.latex }
            return #"\text{slope}"# + mark + slope.latex + #",\quad \text{intercept}"# + mark + intercept.latex
        case .realSet(let set):
            return set.elements.map { element in
                switch element {
                case .math(let node): return node.latex
                case .mark(let mark):
                    return switch mark {
                    case "ℝ": #"\mathbb{R}"#
                    case "∈": #" \in "#
                    case "∖": #" \setminus "#
                    case "∪": #" \cup "#
                    case "≤": #" \le "#
                    case "≥": #" \ge "#
                    case "≠": #" \ne "#
                    case "<", ">", "=": " " + mark + " "
                    case "and", "or": #"\text{ "# + mark + " }"
                    case "(", "[": #"\left"# + mark
                    case ")", "]": #"\right"# + mark
                    case "{": #"\left\{"#
                    case "}": #"\right\}"#
                    case ",": ", "
                    default: mark
                    }
                }
            }.joined()
        case .solutions(let name, let approximate, let roots, _):
            return name + (approximate ? " \\approx " : " = ") + roots.map(\.latex).joined(separator: ", ")
        case .plusMinus(let center, let magnitude):
            return (center.map { $0.latex + " " } ?? "") + #"\pm "# + magnitude.latex
        case .solutionSet(let name, let complex, let exclusions, let restricted):
            let domain = complex ? #" \in \mathbb{C}"# : #" \in \mathbb{R}"#
            let holes = exclusions.isEmpty ? "" : #" \setminus \{"# + exclusions.map(\.latex).joined(separator: ", ") + #"\}"#
            return name + domain + holes + (restricted ? #" \text{ where defined}"# : "")
        case .plot: return ""
        case .parens(let x): return "\\left(\(x.latex)\\right)"
        }
    }

    var unsignedTerm: MathNode? {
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

    @MainActor static let repeatingNumber = /([−-]?[0-9]*\.[0-9]*)¯([0-9]+)/
    @MainActor static let scientificNumber = /([−-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+))[Ee]([+−-]?[0-9]+)/
    @MainActor static let fractionNumber = #/([−-]?)([0-9]+)\s*[/∕]\s*([0-9]+)/#
    static func plainRepetends(_ text: String) -> String {
        guard text.contains("¯") else { return text }
        return text.replacing(/¯([0-9]+)/) { "(\($0.1))" }
    }

    @MainActor var spoken: String {
        switch self {
        case .number(let v):
            if let positive = unsignedTerm { return "minus " + positive.spoken }
            if v == "∞" || v == "+∞" { return "infinity" }
            if let m = v.wholeMatch(of: Self.fractionNumber) {
                if m.2 == "1", let fraction = Self.unitFractions[String(m.3)] { return fraction }
                return "\(m.2) over \(m.3)"
            }
            if let m = v.wholeMatch(of: Self.scientificNumber) {
                return "\(m.1) times ten to the power of \(MathNode.number(String(m.2)).spoken)"
            }
            if let m = v.wholeMatch(of: Self.repeatingNumber) {
                let transition = m.1.hasSuffix(".") ? "" : ", then "
                return "\(m.1)\(transition)\(m.2) repeating"
            }
            if v.hasSuffix("%") { return "\(v.dropLast()) percent" }
            if v.hasSuffix("°") { return "\(v.dropLast()) " + Self.spokenUnit("°", plural: v != "1°") }
            return v
        case .variable(let v): return ["π": "pi", "∞": "infinity", "%": "percent"][v] ?? v
        case .formalVariable(let name): return name == "λ" ? "lambda" : name
        case .coefficients(let items):
            return "Coefficients in descending powers: " + MathNode.vector(items).spoken
        case .unit(let v): return Self.spokenUnit(v)
        case .formWord(let v), .filler(let v): return v
        case .integerResult(let result): return result.spoken
        case .temporal(_, let speech): return speech
        case .text(let v):
            if let operation = Self.operators[v.trimmingCharacters(in: .whitespaces)] { return operation }
            if let speech = Radix.speech(v) { return speech }
            return v.replacing(/[≤≥<>≠=∕]/) { " " + (Self.operators[String($0.0)] ?? String($0.0)) + " " }
                .replacing(Self.scientificNumber) { MathNode.number(String($0.0)).spoken }
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case .divide(.unit(let a), .unit(let b)): return Self.spokenUnit(a + "/" + b)
        case .divide(.number("1"), .number(let b)) where Self.unitFractions[b] != nil:
            return Self.unitFractions[b] ?? ""
        case .divide(let a, let b): return "fraction \(a.spoken) over \(b.spoken), end fraction"
        case .unitParts(let parts, let negative):
            return (negative ? "minus " : "") + parts.map(\.spoken).joined(separator: ", ")
        case .mixed(let whole, let fraction): return "\(whole.spoken) and \(fraction.spoken)"
        case .complexPhase(let magnitude, let phase, let notation):
            if notation == .exponential { return Self.euler(magnitude, phase).spoken }
            let angle = notation == .degrees
                ? Self.polarAngle(phase, notation).spoken : phase.spoken + " radians"
            return "magnitude \(magnitude.spoken), phase \(angle)"
        case .power(let a, .number("2")): return "\(a.groupedSpeech) squared"
        case .power(let a, .number("3")): return "\(a.groupedSpeech) cubed"
        case .power(let a, let b): return "\(a.groupedSpeech) to the power of \(b.groupedSpeech)"
        case .negate(let x): return "minus \(x.groupedSpeech)"
        case .parens(let x): return "open parenthesis, \(x.spoken), close parenthesis"
        case .multiply(let terms):
            return Self.spokenProduct(terms)
        case .horner(let start, let steps):
            var speech = String(repeating: "open parenthesis, ", count: steps.count) + start.spoken
            for step in steps {
                speech += ", close parenthesis times " + step.factor.spoken
                if let offset = step.offset {
                    speech += offset.unsignedTerm.map { " minus " + $0.spoken } ?? ", plus " + offset.spoken
                }
            }
            return speech
        case .add(let terms):
            return terms.enumerated().map { i, term in
                if i == 0 { return term.spoken }
                if let positive = term.unsignedTerm { return " minus " + positive.spoken }
                return ", plus " + term.spoken
            }.joined()
        case .function(let name, let args, let angle):
            if (name == "√" || name == "sqrt"), let x = args.first, args.count == 1 {
                return "the square root of \(x.spoken)" + (x.isAtom ? "" : ", end root")
            }
            if name == "RootOf", args.count == 2 {
                return "real root " + args[1].spoken + " of " + args[0].spoken + ", in increasing order"
            }
            if name == "∫", args.count == 2 {
                return "the antiderivative of \(args[0].spoken), with respect to \(args[1].spoken)"
            }
            if name == "∫", args.count == 4 {
                return "the integral from \(args[0].spoken) to \(args[1].spoken) of \(args[2].spoken), with respect to \(args[3].spoken)"
            }
            let head = ["sin": "sine", "cos": "cosine", "tan": "tangent", "ln": "natural log",
                        "log₁₀": "log base ten", "fresnels": "Fresnel S", "fresnelc": "Fresnel C",
                        "abs": "the absolute value", "cbrt": "the cube root", "asin": "arc sine", "arcsin": "arc sine",
                        "acos": "arc cosine", "arccos": "arc cosine", "atan": "arc tangent", "arctan": "arc tangent",
                        "atan2": "two-argument arc tangent"][name] ?? name
            if name == "log", let argument = args.first {
                return "log base \(args.dropFirst().first?.spoken ?? "ten") of \(argument.spoken)"
            }
            let units = angle == .degrees ? " in degrees" : angle == .radians ? " in radians" : ""
            return args.isEmpty ? head : head + " of " + args.map(\.spoken).joined(separator: ", ") + units
        case .echelon(let matrix): return matrix.spoken
        case .augmentedRREF(let names, let rows):
            let left = names.isEmpty ? "coefficients A" : "coefficient columns " + names.joined(separator: ", ")
            let entries = rows.enumerated().map { i, row in
                "Row \(i + 1): " + row.dropLast().map(\.spokenListEntry).joined(separator: ", ")
                    + "; right-hand side " + (row.last?.spokenListEntry ?? "")
            }
            return "\(left), right-hand side b. " + entries.joined(separator: ". ")
        case .affineSolution(let names, let parameters, let complex, let particular, let directions):
            if parameters.isEmpty, !names.isEmpty {
                return zip(names, particular).map { "\($0) equals \($1.spoken)" }.joined(separator: ", ")
            }
            let lhs = names.isEmpty ? "" : "Coordinates " + names.joined(separator: ", ") + " equal "
            let terms = [MathNode.vector(particular).spoken] + zip(parameters, directions).map {
                $0 + " times the vector " + MathNode.vector($1).spoken
            }
            let domain = parameters.isEmpty ? "" : ". Free parameters "
                + parameters.joined(separator: ", ") + (complex ? " can be any complex numbers" : " can be any real numbers")
            return lhs + "the vector " + terms.joined(separator: ", plus ") + domain
        case .basis(let matrix, let dimension):
            if matrix == .vector([]) { return "Zero subspace, ambient dimension \(dimension)" }
            return "Basis vectors as rows. " + matrix.spoken
        case .vector(let items):
            if case .vector(let first)? = items.first {
                let rows = items.enumerated().map { index, row in
                    let name = index == 0 ? "row" : "Row"
                    let cells = if case .vector(let cells) = row { cells } else { [row] }
                    return "\(name) \(index + 1): " + cells.map(\.spokenListEntry).joined(separator: ", ")
                }
                return "\(items.count) by \(first.count) matrix: " + rows.joined(separator: ". ") + "."
            }
            let entries = items.map(\.spokenListEntry)
            guard let last = entries.last else { return "empty vector" }
            return entries.count == 1 ? last : entries.dropLast().joined(separator: ", ") + " and " + last
        case .interval(let name, let lower, let upper, let closedLower, let closedUpper):
            let left = closedLower ? " less than or equal to " : " less than "
            let right = closedUpper ? " less than or equal to " : " less than "
            return lower.spoken + left + name + right + upper.spoken
        case .bigO(let term): return "big O of " + term.spoken
        case .continuedFraction(let fraction):
            let fixed = fraction.terms.prefix(fraction.periodStart ?? fraction.terms.count).joined(separator: ", ")
            let repeated = fraction.terms.dropFirst(fraction.periodStart ?? fraction.terms.count).joined(separator: ", ")
            let repeating = repeated.isEmpty ? "" : (fixed.isEmpty ? "" : ", then ") + repeated + " repeating"
            return "continued fraction, " + fixed + repeating + (fraction.truncated ? ", and so on" : "")
        case .closedSum(_, _, let formula): return formula.spoken
        case .lineFit(let slope, let intercept, let equation, let approximate):
            let relation = approximate ? " approximately equals " : " equals "
            if let equation { return "y hat" + relation + equation.spoken }
            return "slope" + relation + slope.spoken + ", intercept" + relation + intercept.spoken
        case .realSet(let set): return set.spoken
        case .solutions(let name, let approximate, let roots, _):
            return name + (approximate ? " approximately " : " equals ") + roots.map(\.spokenListEntry).joined(separator: " or ")
        case .plusMinus(let center, let magnitude):
            return (center.map { $0.spoken + " " } ?? "") + "plus or minus " + magnitude.spoken
        case .solutionSet(let name, let complex, let exclusions, let restricted):
            let domain = complex ? "all complex numbers" : "all real numbers"
            let holes = exclusions.isEmpty ? "" : " except " + exclusions.map(\.spoken).joined(separator: ", ")
            return name + " is in " + domain + holes + (restricted ? ", where the equation is defined" : "")
        case .plot(let curves): return "Plot of " + curves.map(\.label).joined(separator: ", ")
        }
    }

    @MainActor static func spokenProduct(_ terms: [MathNode], written: Bool = false) -> String {
        let explicit = written || terms.contains { if case .text = $0 { true } else { false } }
        let terms = terms.filter {
            if case .text(let text) = $0 { return !text.allSatisfy(\.isWhitespace) }
            return true
        }
        var speech = ""
        for (index, term) in terms.enumerated() {
            let unit = term.unitExpression?.source(.plain)
            if index > 0 { speech += explicit || unit != nil ? " " : " times " }
            let singular = index > 0 && (terms[index - 1].unsignedTerm ?? terms[index - 1]) == .number("1")
            speech += unit.map { Self.spokenUnit($0, plural: index > 0 && !singular) } ?? term.groupedSpeech
        }
        return speech
    }

    @MainActor private var groupedSpeech: String { isSum ? MathNode.parens(self).spoken : spoken }
    @MainActor private var spokenListEntry: String { spoken.replacingOccurrences(of: ", plus ", with: " plus ") }

    private static func spokenUnit(_ symbol: String, plural: Bool = false) -> String {
        if let slash = symbol.firstIndex(of: "/") {
            return spokenUnit(String(symbol[..<slash]), plural: plural) + " per " + spokenUnit(String(symbol[symbol.index(after: slash)...]))
        }
        if symbol == "%" { return "percent" }
        let name = UnitChoice.choices.first(where: { $0.symbol == symbol })?.name
            ?? ["d": "day", "yr": "year", "GB": "gigabyte", "MB": "megabyte", "Δ°C": "degree Celsius difference", "Δ°F": "degree Fahrenheit difference",
                "turn": "turn", "gon": "gradian", "gra": "gradian", "tr": "turn", "arcmin": "arcminute", "arcsec": "arcsecond"][symbol]
        guard let name else { return symbol }
        if name.hasPrefix("degrees ") { return plural ? name : "degree " + name.dropFirst("degrees ".count) }
        if name.hasPrefix("degree ") { return plural ? "degrees " + name.dropFirst("degree ".count) : name }
        guard plural else { return name }
        let parts = name.components(separatedBy: " per ")
        let first = parts[0]
        let inflected: String
        if first.hasSuffix("foot") { inflected = first.dropLast(4) + "feet" }
        else if first.hasSuffix("inch") { inflected = first + "es" }
        else if first.hasSuffix("hertz") || first.hasSuffix("s") { inflected = first }
        else { inflected = first + "s" }
        return ([inflected] + parts.dropFirst()).joined(separator: " per ")
    }

    private static let unitFractions = ["2": "one half", "3": "one third", "4": "one quarter",
                                        "5": "one fifth", "6": "one sixth", "7": "one seventh",
                                        "8": "one eighth", "9": "one ninth", "10": "one tenth"]
    private static let operators = ["+": "plus", "−": "minus", "-": "minus", "=": "equals", "≈": "approximately",
                                    "*": "times", "·": "times", "×": "times", "/": "divided by", "!": "factorial", "%": "percent", "∕": "over",
                                    ">": "greater than", "≥": "greater than or equal to", "≠": "not equal to",
                                    "<": "less than", "≤": "less than or equal to"]

    func code(_ language: CodeLanguage) -> String? { source(.code(language)) }

    func exactCopy(_ style: ExactCopy, caretIsXOR: Bool = false, quoteAlgebraSymbols: Bool = false) -> String? {
        let text = source(style == .unicode ? .unicode : caretIsXOR ? .plainPower : .plain,
                          quoteAlgebraSymbols: quoteAlgebraSymbols)
        if case .complexPhase = self, style == .unicode, caretIsXOR {
            return text?.replacingOccurrences(of: "^", with: "**")
        }
        return text
    }

    private enum SourceStyle: Equatable {
        case plain, plainPower, unicode, code(CodeLanguage)

        var floatingPoint: Bool { self == .code(.cpp) || self == .code(.swift) }
        var isCode: Bool { if case .code = self { true } else { false } }

        func function(_ name: String) -> String? {
            let name = name == "√" ? "sqrt" : name
            switch self {
            case .plain, .plainPower, .unicode: return name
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
        if text.hasSuffix("∞") { return text.replacingOccurrences(of: "∞", with: #"\infty"#) }
        guard let (value, exponent) = scientificParts(text) else { return text }
        return "\(value) \\times 10^{\(exponent)}"
    }

    private func source(_ style: SourceStyle, quoteAlgebraSymbols: Bool = false, angleArgument: Bool = false) -> String? {
        func list(_ nodes: [MathNode], wrap: (MathNode) -> Bool = { _ in false }) -> [String]? {
            let parts = nodes.compactMap { operand($0, wrap: wrap($0)) }
            return parts.count == nodes.count ? parts : nil
        }
        func operand(_ node: MathNode, wrap: Bool) -> String? {
            node.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols, angleArgument: angleArgument)
                .map { wrap ? "(\($0))" : $0 }
        }

        switch self {
        case .number(let value):
            let n = Self.plain(value).replacing(/\s*∕\s*/) { _ in "/" }
            if let fraction = n.wholeMatch(of: #/(-?)([0-9]+)/([0-9]+)/#) {
                return MathNode.divide(.number(String(fraction.2)), .number(String(fraction.3)))
                    .source(style, quoteAlgebraSymbols: quoteAlgebraSymbols).map { (fraction.1.isEmpty ? "" : style == .unicode ? "−" : "-") + $0 }
            }
            let unsigned = String(n.drop(while: { "+-".contains($0) }))
            if unsigned == "∞" || unsigned == "i" {
                if style == .unicode { return value }
                let negative = n.hasPrefix("-")
                let node = MathNode.variable(unsigned)
                return (negative ? MathNode.negate(node) : node).source(style, quoteAlgebraSymbols: quoteAlgebraSymbols)
            }
            guard style.isCode else { return style == .unicode ? value : Self.plainRepetends(n) }
            if style == .code(.python), let scientific = Self.scientificParts(n), !scientific.0.contains("."),
               let power = Int(scientific.1), power >= 0 {
                return scientific.0 == "1" ? "10**\(power)" : "(\(scientific.0)*10**\(power))"
            }
            guard n.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?/) != nil else { return nil }
            if n.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) }) {
                if style.floatingPoint {
                    guard let integer = Int64(n), integer.magnitude <= 1 << 53 else { return nil }
                    return n + ".0"
                }
                if n.count > 4_000 {
                    guard let hex = qalc_decimal_hex(n) else { return nil }
                    defer { free(hex) }
                    return String(cString: hex)
                }
            } else if style.floatingPoint || style == .code(.python) {
                guard let value = Double(n), value.isFinite,
                      value != 0 || n.split(whereSeparator: { "Ee".contains($0) })[0].allSatisfy({ "-0.".contains($0) }) else {
                    return nil
                }
            }
            return n
        case .variable(let v):
            if !style.isCode, v == "C" || v.wholeMatch(of: /C_[0-9]+/) != nil {
                return "'\(v)'"
            }
            if angleArgument, v.wholeMatch(of: Reading.name) != nil,
               !Reading.nativeSymbols.contains(v), !Reading.constants.contains(v) {
                return "'\(v)'"
            }
            if quoteAlgebraSymbols, v.count == 1, let letter = v.first,
               letter.isASCII && letter.isLetter, !["x", "y", "z"].contains(v) {
                if style.isCode { return v == "e" || v == "i" ? nil : v }
                return "'\(v)'"
            }
            switch style {
            case .plain, .plainPower: return ["π": "pi", "∞": "inf"][v] ?? v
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
        case .formalVariable(let name): return style.isCode ? nil : "'\(name)'"
        case .coefficients(let items):
            let values = items.compactMap { $0.source(style, quoteAlgebraSymbols: true) }
            return values.count == items.count ? "[" + values.joined(separator: ", ") + "]" : nil
        case .unit(let value):
            if angleArgument {
                return ["°": "deg", "gra": "gon", "grad": "gon", "tr": "turn"][value] ?? value
            }
            return style.isCode ? nil : ["′": "arcmin", "″": "arcsec"][value] ?? (style == .unicode ? value : Self.plain(value))
        case .text("…") where !style.isCode: return style == .unicode ? "…" : "..."
        case .temporal, .text, .formWord, .filler, .integerResult, .plot: return nil
        case .unitParts(let parts, let negative):
            guard !style.isCode, let terms = list(parts) else { return nil }
            let sum = terms.joined(separator: " + ")
            return negative ? (style == .unicode ? "−" : "-") + (terms.count > 1 ? "(\(sum))" : sum) : sum
        case .add(let terms):
            return list(terms).map(Self.signed)
        case .horner(let start, let steps):
            guard let first = operand(start, wrap: false) else { return nil }
            var output = String(repeating: "(", count: steps.count) + first
            let multiply = style == .unicode ? " · " : "*"
            for step in steps {
                guard let factor = operand(step.factor, wrap: false) else { return nil }
                output += ")" + multiply + factor
                if let offset = step.offset {
                    guard let term = operand(offset, wrap: false) else { return nil }
                    output += Self.signed(["", term])
                }
            }
            return output
        case .multiply(let factors):
            if style.isCode { return list(factors, wrap: \.needsProductParens)?.joined(separator: "*") }
            var result = ""
            for (index, factor) in factors.enumerated() {
                if let unit = factor.unitExpression {
                    guard let part = unit.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols,
                                                 angleArgument: angleArgument) else { return nil }
                    if !result.isEmpty { result += angleArgument ? "*" : part.hasPrefix("°") || part == "%" ? "" : " " }
                    result += part
                } else {
                    let nextUnit = factors.dropFirst(index + 1).first?.unitExpression
                    let dividedAngle: Bool
                    if case .divide = factor.unsignedTerm ?? factor, case .unit(let unit) = nextUnit {
                        dividedAngle = ["rad", "turn", "°"].contains(unit)
                    } else {
                        dividedAngle = false
                    }
                    guard let part = operand(factor, wrap: dividedAngle || factor.isSum || (nextUnit == nil && factor.needsProductParens)) else { return nil }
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
            if style.isCode {
                let integers = a.integerLiteral && b.integerLiteral
                if style == .code(.python), integers {
                    return "__import__(\"fractions\").Fraction(\(numerator), \(denominator))"
                }
                if style.floatingPoint, integers {
                    guard let divisor = UInt64(denominator.dropLast(2)), divisor.nonzeroBitCount == 1 else { return nil }
                }
                if style == .code(.python), b.hugeInteger || a.hugeInteger { return nil }
            }
            let slash = style == .unicode && unitExpression == nil ? "⁄" : "/"
            return numerator + slash + denominator
        case .complexPhase(let magnitude, let phase, let notation):
            guard !style.isCode,
                  let radius = magnitude.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols) else { return nil }
            let factor = magnitude.needsProductParens ? "(\(radius))" : radius
            if case .function("atan2", let arguments, nil) = phase {
                guard let radians = MathNode.function("atan2rad", arguments, angle: nil).source(style) else { return nil }
                return "\(factor)*exp(i*\(radians))"
            }
            if notation == .exponential {
                guard let exponent = Self.imaginaryPhase(phase).source(style) else { return nil }
                return (magnitude == .number("1") ? "" : factor + "*") + "exp(" + exponent + ")"
            }
            guard let theta = phase.source(style) else { return nil }
            let angle = phase.needsProductParens || phase.unsignedTerm?.needsProductParens == true
                ? "(\(theta))" : theta
            let unit = notation == .degrees ? "deg" : "rad"
            let argument = "\(angle)*\(unit)"
            return "\(factor)*(cos(\(argument))+i*sin(\(argument)))"
        case .mixed(let whole, let fraction):
            guard !style.isCode, let a = operand(whole, wrap: false),
                  let b = fraction.source(.plain) else { return nil }
            return a + " " + b
        case .power(let base, let exponent):
            guard let a = operand(base, wrap: !base.isAtom), let b = operand(exponent, wrap: !exponent.isAtom) else { return nil }
            switch style {
            case .plain: return a + "^" + b
            case .plainPower: return a + "**" + b
            case .unicode:
                let digits = Dictionary(uniqueKeysWithValues: zip("0123456789−-", "⁰¹²³⁴⁵⁶⁷⁸⁹⁻⁻"))
                if let n = exponent.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols), n.allSatisfy({ digits[$0] != nil }) {
                    return a + String(n.compactMap { digits[$0] })
                }
                return a + "^" + b
            case .code(.python): return a + "**" + b
            case .code(.cpp): return "std::pow(\(a), \(b))"
            case .code(.swift): return "Foundation.pow(\(a), \(b))"
            }
        case .negate(let x): return operand(x, wrap: x.isSum).map { (style == .unicode ? "−" : "-") + $0 }
        case .function(let name, let args, let angle):
            if style.isCode, ["√", "sqrt"].contains(name), args.count == 1, let positive = args[0].unsignedTerm {
                guard style == .code(.python), let argument = positive.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols) else { return nil }
                return "(math.sqrt(\(argument))*1j)"
            }
            if style == .unicode, ["√", "sqrt"].contains(name), let value = args.first, args.count == 1 {
                return operand(value, wrap: !value.isAtom).map { "√" + $0 }
            }
            if style.isCode {
                guard angle == nil || angle == .radians else { return nil }
                if name == "log", let arguments = list(args) {
                    if arguments.count == 1 { return style.function("log10").map { $0 + "(" + arguments[0] + ")" } }
                    if style != .code(.python) { return nil }
                }
            }
            let operands = if angle == .degrees { args.map { MathNode.multiply([$0, .unit("°")]) } }
                else if angle == .radians, !style.isCode { args.map { MathNode.multiply([$0, .unit("rad")]) } }
                else { args }
            let isAngleArgument = angle != nil || angleArgument || (!style.isCode && ["sin", "cos", "tan", "cis"].contains(name))
            let arguments = operands.compactMap {
                $0.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols, angleArgument: isAngleArgument)
            }
            guard let call = style.function(name), arguments.count == operands.count else { return nil }
            return call + "(" + arguments.joined(separator: ", ") + ")"
        case .interval(let name, let lower, let upper, let closedLower, let closedUpper):
            guard !style.isCode, let low = lower.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols), let high = upper.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols) else { return nil }
            let included = style == .unicode ? " ≤ " : " <= "
            return low + (closedLower ? included : " < ") + name + (closedUpper ? included : " < ") + high
        case .bigO(let term):
            guard !style.isCode, let argument = operand(term, wrap: false) else { return nil }
            return "O(" + argument + ")"
        case .continuedFraction(let fraction):
            guard !style.isCode else { return nil }
            return "[" + fraction.prefix + fraction.period.map { $0 == " " ? " " : String($0) + "̅" }.joined() + "]"
        case .closedSum(let name, let lower, let formula):
            guard !style.isCode, let expression = operand(formula, wrap: false) else { return nil }
            let mark = style == .unicode ? "≥" : ">="
            return "\(expression) if \(name) \(mark) \(lower); 0 if \(name) < \(lower)  (\(name) ∈ ℤ)"
        case .lineFit(let slope, let intercept, let equation, let approximate):
            guard !style.isCode else { return nil }
            let mark = approximate ? " ≈ " : " = "
            if let equation, let expression = operand(equation, wrap: false) { return "ŷ" + mark + expression }
            guard let m = operand(slope, wrap: false), let b = operand(intercept, wrap: false) else { return nil }
            return "slope" + mark + m + ", intercept" + mark + b
        case .realSet(let set):
            guard !style.isCode else { return nil }
            let unicode = style == .unicode
            let marks = ["ℝ": "R", "∈": "in", "∖": "\\", "∪": "union", "≤": "<=", "≥": ">=", "≠": "!="]
            let pieces = set.elements.compactMap { element -> String? in
                switch element {
                case .math(let node): return operand(node, wrap: false)
                case .mark(let mark):
                    let text = unicode ? mark : marks[mark] ?? mark
                    return switch mark {
                    case "∈", "∖", "∪", "≤", "≥", "≠", "<", ">", "=", "and", "or": " " + text + " "
                    case ",": ", "
                    default: text
                    }
                }
            }
            return pieces.count == set.elements.count ? pieces.joined() : nil
        case .solutions(let name, let approximate, let roots, _) where !style.isCode:
            return list(roots).map { name + (approximate ? " ≈ " : " = ") + $0.joined(separator: ", ") }
        case .solutionSet(let name, let complex, let exclusions, _):
            guard !style.isCode, let values = list(exclusions) else { return nil }
            let domain = complex ? " ∈ ℂ" : " ∈ ℝ"
            return name + domain + (values.isEmpty ? "" : " ∖ {" + values.joined(separator: ", ") + "}")
        case .plusMinus: return nil
        case .solutions where style.isCode: return nil
        case .echelon(let matrix):
            return matrix.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols)
        case .augmentedRREF(let names, let rows):
            guard !style.isCode else { return nil }
            let labels = names.isEmpty ? "A" : names.joined(separator: ", ")
            let values = rows.compactMap { row -> String? in
                guard let cells = list(row), let rhs = cells.last else { return nil }
                return cells.dropLast().joined(separator: ", ") + " | " + rhs
            }
            guard values.count == rows.count else { return nil }
            return "[\(labels) | b] = [" + values.joined(separator: "; ") + "]"
        case .affineSolution(let names, let parameters, let complex, let particular, let directions):
            guard !style.isCode else { return nil }
            if parameters.isEmpty, !names.isEmpty, let values = list(particular) {
                return zip(names, values).map { "\($0) = \($1)" }.joined(separator: ", ")
            }
            guard let point = operand(.vector(particular), wrap: false),
                  let basis = list(directions.map(MathNode.vector)) else { return nil }
            let lhs = names.isEmpty ? "" : "(" + names.joined(separator: ", ") + ") = "
            let domain = parameters.isEmpty ? "" : "  (" + parameters.joined(separator: ", ")
                + (complex ? " ∈ ℂ)" : " ∈ ℝ)")
            return lhs + ([point] + zip(parameters, basis).map { $0 + $1 }).joined(separator: " + ") + domain
        case .basis(let matrix, let dimension):
            guard !style.isCode else { return nil }
            if matrix == .vector([]) { return "nullspace(identity(\(dimension)))" }
            return matrix.source(style, quoteAlgebraSymbols: quoteAlgebraSymbols)
        case .vector(let items), .solutions(_, _, let items, _):
            if items.isEmpty, style.floatingPoint { return nil }
            guard let parts = list(items) else { return nil }
            if style == .code(.cpp) { return "std::vector{" + parts.joined(separator: ", ") + "}" }
            return "[" + parts.joined(separator: ", ") + "]"
        case .parens(let x):
            return operand(x, wrap: true)
        }
    }

    private static func affineLatexName(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: "\\_")
    }

    private var integerLiteral: Bool {
        switch self {
        case .number(let n):
            if n.wholeMatch(of: /[−-]?[0-9]+/) != nil { return true }
            if let parts = Self.scientificParts(Self.plain(n)), !parts.0.contains("."),
               let exponent = Int(parts.1), exponent >= 0 { return true }
            return false
        case .negate(let value), .parens(let value): return value.integerLiteral
        default: return false
        }
    }

    private var hugeInteger: Bool {
        switch self {
        case .number(let n):
            return integerLiteral && (n.count > 308 || (Self.scientificParts(Self.plain(n)).flatMap { Int($0.1) } ?? 0) > 308)
        case .negate(let value), .parens(let value): return value.hugeInteger
        default: return false
        }
    }

    private var unitExpression: MathNode? {
        switch self {
        case .unit: self
        case .variable("%"): .unit("%")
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
