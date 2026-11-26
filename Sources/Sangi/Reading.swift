import Foundation

/// What was typed, put the way libqalculate reads it: the one place every spelling of a command is handled.
/// Verbs at the front (factor 360, solve x^2 = 4, ∫ 0..1 x^2), targets at the end (255 in hex, 5 ft in cm,
/// 100 C to F), and words libqalculate would otherwise split into units (gcd 12 18, 15% of 80, 5 choose 2).
struct Reading: Equatable {
    static var token: Regex<Substring> { #/"(?:[^"\\]|\\.)*(?:"|$)|'(?:[^'\\]|\\.)*(?:'|$)|0[xX][0-9a-fA-F]+(?:\.[0-9a-fA-F]*)?(?:[pP][+-]?\d+)?|0[bB][01]+|0[oO][0-7]+|(?:\d+(?:\.(?!\.)\d*)?|\.\d+)(?:[eE][+\-−]?\d+)?|[\p{L}_][\p{L}\p{Nd}_]*|\*\*|->|\s+|./# }
    static var name: Regex<Substring> { /[\p{L}_][\p{L}\p{Nd}_]*/ }

    static func assignment(in input: String) -> (name: String, source: String)? {
        guard let match = input.wholeMatch(of: /\s*([\p{L}_][\p{L}\p{Nd}_]*)\s*=(?!=)([\s\S]*)/) else { return nil }
        return (String(match.1), String(match.2))
    }

    static func isCall(_ input: String, after index: String.Index) -> Bool {
        input[index...].first { !$0.isWhitespace } == "("
    }

    static func names(in input: String) -> Set<String> {
        Set(input.matches(of: token).compactMap { match in
            guard match.0.wholeMatch(of: name) != nil, !isCall(input, after: match.range.upperBound) else { return nil }
            return String(match.0)
        })
    }

    static func usesLeadingOperator(_ input: String) -> Bool {
        input.firstMatch(of: #/^\s*(?:[*/×÷^]|[+−-]\s)/#) != nil
    }

    static func usesWholeModulus(_ left: Substring) -> Bool {
        left.prefixMatch(of: /\s*(?:nCr|binomial|comb)\s*\(/.ignoresCase()) != nil
    }

    var expression: String
    var factor = false            // factor the whole line: 2³ · 3² · 5
    var expand = false            // multiply the whole line out
    var form: AnswerForm?         // asked for in words: 255 to hex, 1/3 in decimal
    var missingModulus = false
    var logReading: String?
    var diagnostic: InputDiagnostic?
    var unfinished = false
    var baseTitle: String?
    var solving = false

    static let unitAliases = ["lbs": "lb", "kgs": "kg", "mins": "min", "yrs": "yr",
                              "sec": "s", "secs": "s", "mo": "month", "sqft": "ft^2", "degc": "°C", "degf": "°F"]

    // A conversion word can also be an inch or an electrical unit. Split only at top level.
    static func conversions(in input: String, isFunction: (String) -> Bool = { _ in false }) -> [Range<String.Index>] {
        let tokens = input.matches(of: token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        var depth = 0
        var cuts: [Range<String.Index>] = []
        var start = input.startIndex
        for (i, match) in tokens.enumerated() {
            let word = match.0.lowercased()
            if ["(", "[", "{"].contains(word) { depth += 1 }
            if [")", "]", "}"].contains(word) { depth -= 1 }
            guard depth == 0, i > 0, match.range.lowerBound > start else { continue }
            let previous = tokens[i - 1]
            let next = i + 1 < tokens.count ? tokens[i + 1] : nil
            if !["→", "->"].contains(word) {
                guard ["to", "in", "into", "as"].contains(word),
                      input[input.index(before: match.range.lowerBound)].isWhitespace,
                      next == nil || input[match.range.upperBound].isWhitespace else { continue }
                if word == "in" {
                    if next == nil, !cuts.isEmpty, ["ft", "yd", "mi"].contains(previous.0) { continue }
                    if next == nil, previous.0.first?.isNumber == true,
                       i < 2 || tokens[i - 2].0 != "^" { continue }
                    if let next {
                        if ["/", "∕", "×", "*", "^", ")", "%", "→", "->", "to", "as", "into"].contains(next.0.lowercased()) { continue }
                        if next.0 == "+", previous.0.first?.isNumber == true { continue }
                        if next.0 == "-", previous.0.first?.isNumber == true,
                           i + 2 < tokens.count, tokens[i + 2].0.first?.isNumber == true { continue }
                        if previous.0.first?.isNumber == true, next.0.first?.isNumber == true, i + 2 < tokens.count,
                           tokens[i + 2].0.wholeMatch(of: name) != nil { continue }
                        if cuts.isEmpty, !isForm(next.0), next.0.lowercased() != "base" {
                            let text = String(next.0)
                            if ["x", "y", "z"].contains(text) || isCall(input, after: next.range.upperBound)
                                || isFunction(text) || (text.count > 2 && "xyz".contains(text.last!) && isFunction(String(text.dropLast()))) { continue }
                        }
                        if next.0.lowercased() == "in", i + 2 < tokens.count { continue }
                    }
                }
            }
            cuts.append(match.range)
            start = next?.range.lowerBound ?? input.endIndex
        }
        return cuts
    }

    static func trimmed(_ text: Substring) -> Substring {
        let start = text.firstIndex { !$0.isWhitespace } ?? text.endIndex
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return text[start...] }
        return text[start...last]
    }

    private static func startsNumber(_ index: String.Index, in source: String) -> Bool {
        guard index > source.startIndex else { return true }
        let previous = source[source.index(before: index)]
        return !previous.isLetter && !previous.isNumber && previous != "_" && previous != "."
    }

    // Use the same interpretation for evaluation and the typeset overlay.
    static func numbers(_ source: String, display: Bool = false) -> (String, InputDiagnostic?) {
        let protected = source.matches(of: token).filter {
            $0.0.hasPrefix("\"") || $0.0.hasPrefix("'") || $0.0.lowercased().hasPrefix("0x")
        }.map(\.range)
        if let exponent = source.matches(of: /\d[eE][+−-]?\d+([_ ]+)\d/).first(where: {
            let separator = $0.1
            return !protected.contains { $0.overlaps(separator.indicesRange) }
                && (separator.contains("_") || separatorContext(at: separator.startIndex, in: source) != "[")
        }) {
            return (source, .issue("Write the exponent without separators", in: source, on: exponent.1.indicesRange))
        }
        let mixed = source.matches(of: /(\d+) +(\d+)\/(\d+)(?![\d.])/).filter { match in
            startsNumber(match.range.lowerBound, in: source) && !protected.contains { $0.overlaps(match.range) }
                && separatorContext(at: match.range.lowerBound, in: source) != "["
        }
        let editable = source.matches(of: /(?:\d+(?:(?:[.,_] *| +)\d+)+|\.\d+(?:[.]\d+)+)/).flatMap { m in
            guard startsNumber(m.range.lowerBound, in: source), !protected.contains(where: { $0.overlaps(m.range) }) else {
                return [Regex<Substring>.Match]()
            }
            let groups = switch separatorContext(at: m.range.lowerBound, in: source) {
            case "[": m.0.matches(of: /\d+(?:[._]\d+)+/)
            case "(": m.0.matches(of: /\d+(?:(?:[._] *| +)\d+)+/)
            default: m.0.matches(of: /.+/)
            }
            return groups.filter { group in
                !mixed.contains(where: { $0.range.overlaps(group.range) }) && group.0.matches(of: /, +/).count < 2
            }
        }
        for m in editable {
            let groups = m.0.split(whereSeparator: { ",_ .".contains($0) })
            let marks = m.0.indices.filter {
                ",_ .".contains(m.0[$0]) && ($0 == m.0.startIndex || m.0[m.0.index(before: $0)].isNumber)
            }
            let dots = marks.filter { m.0[$0] == "." }
            if dots.count > 1 {
                let example = groups.joined()
                return (source, .issue("Use `.` once", in: source, on: dots[1]..<source.index(after: dots[1]),
                                       replacing: groups.dropFirst().allSatisfy { $0.count == 3 } ? m.range : nil, with: example))
            }
            let separators = marks.filter { m.0[$0] != "." }
            guard !separators.isEmpty else { continue }
            // A decimal point terminates the grouped integer part.
            let invalid = separators.filter { mark in
                (dots.first.map { mark > $0 } ?? false)
                    || m.0[m.0.index(after: mark)...].drop(while: { $0 == " " }).prefix(while: \.isNumber).count != 3
            }
            guard let mark = invalid.first else { continue }
            if m.0[mark] == ",", separators.count == 1, dots.isEmpty {
                return (source, .issue("Use a decimal point", in: source, on: mark..<source.index(after: mark), replacing: m.range, with: groups.joined(separator: ".")))
            }
            let gap = mark..<(m.0[mark...].firstIndex { $0 != " " } ?? m.0.index(after: mark))
            let span = gap.isEmpty ? mark..<m.0.index(after: mark) : gap
            let edit = invalid.count == 1 && separators.allSatisfy { m.0[$0] == " " } ? span : nil
            return (source, .issue("Missing operator", in: source, on: span, replacing: edit, with: " × ", label: "Add an operator", example: "×"))
        }
        var edits: [(Range<String.Index>, String)] = []
        for m in editable { edits.append((m.range, m.0.filter { !",_ ".contains($0) })) }
        if !display {
            for m in mixed { edits.append((m.range, "(\(m.1) + \(m.2)/\(m.3))")) }
        }
        var result = source
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            result.replaceSubrange(range, with: replacement)
        }
        let literal = result.matches(of: token).filter {
            $0.0.hasPrefix("\"") || $0.0.hasPrefix("'") || $0.0.lowercased().hasPrefix("0x")
        }.map(\.range)
        result = result.replacing(/(?<left>\d)[ \t]*[xX][ \t]*(?=\d)/) { m in
            literal.contains(where: { $0.overlaps(m.range) }) ? String(m.0) : "\(m.left) \(display ? "✕" : "×") "
        }
        return (result, nil)
    }

    private static func separatorContext(at index: String.Index, in input: String) -> Character? {
        var stack: [Character?] = []
        var previous: Substring = ""
        for match in input[..<index].matches(of: token) where !match.0.allSatisfy(\.isWhitespace) {
            switch match.0 {
            case "[", "{": stack.append("[")
            case "(": stack.append(previous.wholeMatch(of: name) == nil ? nil : "(")
            case ")", "]", "}": _ = stack.popLast()
            default: break
            }
            previous = match.0
        }
        return stack.compactMap { $0 }.last
    }

    static func isIncompleteNumber(_ source: String) -> Bool {
        guard let m = source.firstMatch(of: /(?:(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+−-]|E)|0[xXbBoO])\s*$/),
              startsNumber(m.range.lowerBound, in: source) else { return false }
        return !source.matches(of: token).contains { $0.0.hasPrefix("\"") && $0.range.overlaps(m.range) }
    }

    /// While a conversion target is missing, only the left-hand expression is ready to evaluate.
    static func pendingConversionSource(in input: String) -> String? {
        guard let last = conversions(in: input).last,
              input[last.upperBound...].allSatisfy(\.isWhitespace) else { return nil }
        return String(trimmed(input[..<last.lowerBound]))
    }

    private static var expressionVerb: Regex<Substring> {
        /factor(?:s|ize|ise)?|expand|solve|simplify|eval(?:uate)?|calc(?:ulate)?|compute/.ignoresCase()
    }

    init(_ typed: String, hasAns: Bool = false, isFunction: (String) -> Bool = { _ in false },
         arity: (String) -> Int? = { _ in nil }) {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        expression = s
        let cuts = Self.conversions(in: typed, isFunction: isFunction)
        if let issue = InputDiagnostic.check(typed, cuts: cuts, hasAns: hasAns, arity: arity) {
            diagnostic = issue
            if issue.isError { return }
        }
        if Self.isIncompleteNumber(s) { unfinished = true; return }

        var factorsTarget: Substring?
        var otherForm: Substring?
        var baseTarget: Substring?
        if let first = cuts.first {
            s = String(Self.trimmed(typed[..<first.lowerBound]))
            for (i, cut) in cuts.enumerated() {
                let word = Self.trimmed(typed[cut.upperBound..<(i + 1 < cuts.count ? cuts[i + 1].lowerBound : typed.endIndex)])
                let key = word.lowercased()
                if let target = Self.targets[key] {
                    form = target ?? .factors
                    if target == nil { factorsTarget = word } else { otherForm = word }
                    baseTitle = nil
                } else if Self.expansionNames.contains(key) {
                    otherForm = word
                    if form == .factors { form = .exact }
                    expand = true
                } else if let title = Self.baseName(key) {
                    form = .base
                    baseTitle = title
                    baseTarget = word
                    otherForm = word
                } else {
                    s += " to " + word
                }
            }
        }
        if Self.isIncompleteNumber(s) { unfinished = true; return }
        if hasAns, Self.usesLeadingOperator(typed) { s = "ans " + s }
        let arguments = Self.spacedArguments(s, isFunction: isFunction)
        let acceptsSpacedArguments = arguments.map { args in
            guard Self.verb(Self.expressionVerb, in: s) == nil, let max = arity(String(args.name)) else { return false }
            return max < 0 || args.values.count <= max
        } ?? false
        let boundedIntegral = s.firstMatch(of: /^(?:∫|(?:int|integral|integrate)\s).*\.\./.ignoresCase()) != nil
        let normalized = !acceptsSpacedArguments && !boundedIntegral ? Self.numbers(s) : (s, nil)
        if let issue = normalized.1 {
            diagnostic = s == typed ? issue : Self.numbers(typed).1 ?? issue
            return
        }
        s = normalized.0
        s = Self.unitWords(s)
        // A temperature pair supplies the context for bare C/F, including parenthesized quantities.
        if let m = s.wholeMatch(of: /(.*?)(°?[CFK])(\s*\)*\s*) to (°?[CFK])/.ignoresCase()),
           m.1.last.map({ $0.isWhitespace || $0.isNumber || $0 == ")" }) == true,
           m.2.uppercased() != m.4.uppercased() || m.2.hasPrefix("°") || m.4.hasPrefix("°") {
            func unit(_ u: Substring) -> String { u.uppercased() == "K" ? "K" : "°" + u.uppercased().suffix(1) }
            s = "\(m.1) \(unit(m.2))\(m.3) to \(unit(m.4))"
        }
        if diagnostic == nil { diagnostic = InputDiagnostic.temperature(in: typed, readAs: s) }
        // kWh is a product in libqalculate, including when used as a target.
        if let m = s.wholeMatch(of: /(.+(?:\s+to\s+|→|->)\s*)kWh/.ignoresCase()) {
            s = "\(m.1)kW·h"
        }

        if let m = s.wholeMatch(of: /([A-Za-z]+)\s+(pi|π|e|i)/.ignoresCase()),
           let target = Self.targets[m.1.lowercased()] ?? nil {
            s = String(m.2)
            form = form ?? target
        }
        // "hex 255", "binary 10": a form named before a plain number. hex(ff) still reads ff as hexadecimal.
        if let m = s.wholeMatch(of: /([A-Za-z]+)\s+((?:\d(?:[eE](?=[+\-−]?\d))?|[.\s+\-−*×·⋅\/÷^()!])+)/),
           m.2.contains(where: \.isNumber), let target = Self.targets[m.1.lowercased()] ?? nil {
            s = String(m.2)
            form = form ?? target
        }

        // Verbs at the front, each with every spelling.
        if let command = s.prefixMatch(of: Self.expressionVerb), let rest = Self.verb(Self.expressionVerb, in: s) {
            let name = command.0.lowercased()
            s = rest
            if name.hasPrefix("factor") { factor = true }
            else if name == "expand" { expand = true }
            else if name == "solve" { solving = true }
        } else if let rest = s.hasPrefix("∫") ? s.dropFirst().trimmingCharacters(in: .whitespaces)
            : Self.verb(/integrate|integral/, in: s) ?? Self.verb(/int/, in: s, parens: false) {
            if let b = rest.wholeMatch(of: /(\S+?)\s*\.\.\s*(\S+)\s+(.+)/) {
                s = "integrate(\(b.3), \(b.1), \(b.2))"
            } else if s.prefixMatch(of: /int\s/.ignoresCase()) != nil,
                      Self.names(in: rest).isDisjoint(with: ["x", "y", "z"]) {
                s = "int(\(rest))"
            } else { s = "integrate(\(rest))" }
        }
        if (factor || factorsTarget != nil), let otherForm {
            let last = factorsTarget.flatMap { $0.startIndex > otherForm.startIndex ? $0 : nil } ?? otherForm
            let other = Self.baseName(otherForm.lowercased())?.lowercased()
                ?? (Self.targets[otherForm.lowercased()] ?? nil)?.title.lowercased()
                ?? "expanded"
            diagnostic = .issue("Pick one: factors or \(other)", in: typed, on: last.indicesRange, error: false)
        }
        factor = form == .factors || (factor && form == nil && !expand)
        if baseTitle != nil, let baseTarget { s += " to " + baseTarget.lowercased() }
        solving = solving || s.firstMatch(of: /(?:^|[^<>=!])=(?!=)/) != nil
        if let issue = InputDiagnostic.emptySlot(in: s) {
            s = issue.expression
            if diagnostic == nil, let original = InputDiagnostic.emptySlot(in: typed) { diagnostic = original.issue }
        }
        if let args = Self.spacedArguments(s, isFunction: isFunction) {
            s = "\(args.name)(\(args.values.joined(separator: ", ")))"
        }
        if let mod = InputDiagnostic.modulus(in: s) {
            let operand = s[mod.operand].trimmingCharacters(in: .whitespaces)
            missingModulus = operand.isEmpty
            // Modular combinations take the modulus as a whole, including the sum in the suggested fix.
            if !operand.isEmpty, Self.usesWholeModulus(s[..<mod.keyword.lowerBound]) {
                s = String(s[..<mod.operand.lowerBound]) + " (\(operand))"
            }
        }
        let source = Self.rewriteCalls(s)
        var usesCommonLog = false
        expression = source.replacing(Self.token) { match in
            guard match.0.lowercased() == "log" else { return String(match.0) }
            let tail = source[match.range.upperBound...].drop(while: \.isWhitespace)
            guard let next = tail.first, !"₀₁₂₃₄₅₆₇₈₉".contains(next),
                  next != "(" || Self.singleArgument(tail, separators: ",;") != nil else { return String(match.0) }
            usesCommonLog = true
            return "log10"
        }
        if usesCommonLog { logReading = "log₁₀" }
    }

    static func spacedArguments(_ source: String, isFunction: (String) -> Bool) -> (name: Substring, values: [Substring])? {
        guard let m = source.wholeMatch(of: /([A-Za-z]\w*)\s+(.+)/), isFunction(String(m.1)) else { return nil }
        let args = m.2.split(whereSeparator: \.isWhitespace).map { $0.last == "," ? $0.dropLast() : $0 }
        guard args.allSatisfy({ $0.wholeMatch(of: /[+\-−]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+\-−]?\d+)?/) != nil }) else { return nil }
        return (m.1, args)
    }

    static func baseName(_ word: String) -> String? {
        if let match = word.wholeMatch(of: /base\s+(.+)/) { return "Base \(match.1)" }
        return ["oct": "Octal", "octal": "Octal", "duodecimal": "Duodecimal", "roman": "Roman",
                "bijective": "Bijective", "sexagesimal": "Sexagesimal"][word]
    }

    static let expansionNames: Set<String> = ["expanded", "expand", "expansion"]

    static func isForm(_ word: Substring) -> Bool {
        targets.keys.contains(word.lowercased()) || baseName(word.lowercased()) != nil
    }

    private static func unitWords(_ source: String) -> String {
        source.replacing(#/
            "(?:[^"\\]|\\.)*" | '(?:[^'\\]|\\.)*'
            | (?<temp>°\s*|\bdeg(?:rees?)?\s+)(?<scale>Celsius|Fahrenheit|[CF])\b
            | (?<unit>\b(?:fl(?:uid)?\s+oz|cu(?:bic)?\s+ft|nautical\s+miles?|light\s+years?|metric\s+tons?|(?:US|imperial)\s+gallons?)\b)
            /#.ignoresCase()) { m in
            if let scale = m.scale { return "°" + scale.prefix(1).uppercased() }
            guard let unit = m.unit?.lowercased().split(whereSeparator: \.isWhitespace).first else { return String(m.0) }
            return ["fl": "floz", "fluid": "floz", "cu": "ft^3", "cubic": "ft^3", "nautical": "nmi",
                    "light": "lightyear", "metric": "t", "us": "gal", "imperial": "gal_UK"][unit] ?? String(m.0)
        }
    }

    private static func rewriteCalls(_ s: String) -> String {
        s.replacing(#/
            "(?:[^"\\]|\\.)*" | '(?:[^'\\]|\\.)*'
            | (?<degrees>\d)\s*deg(?:rees?)?\b
            | (?<percent>%\s*of\b)
            | (?<left>\([^()]+\)|\d+(?:\.\d+)?(?:e[+\-−]?\d+)?|[\p{L}_]\w*)\s+choose\s+
              (?<right>\([^()]+(?:\)|$)|[+\-−]?\d+(?:\.\d+)?(?:e[+\-−]?\d+)?|[\p{L}_]\w*)
            | (?<overload>\b(?:inv|pow))\s*(?=\()
            | (?<prefix>\b|\d)factor(?:s|ize|ise)?\s*\(
            /#.ignoresCase()) { match in
            if let degrees = match.degrees { return "\(degrees)°" }
            if match.percent != nil { return "% × " }
            if let left = match.left, let right = match.right {
                let operand = right.hasPrefix("(") && !right.hasSuffix(")") ? "\(right))" : String(right)
                return "binomial(\(left), \(operand))"
            }
            if let name = match.overload?.lowercased() {
                let commas = topLevelSeparators(callArguments(s[match.range.upperBound...]))
                if name == "inv", commas == 1 { return "modinv" }
                if name == "pow", commas == 2 { return "powmod" }
            }
            // A nested factor call keeps its value, but only if it has a single argument.
            if let prefix = match.prefix, singleArgument(s[s.index(before: match.range.upperBound)...]) != nil {
                return "\(prefix)("
            }
            return String(match.0)
        }
    }

    /// Target words after to/in/as/→; nil means factor.
    private static let targets: [String: AnswerForm?] = [
        "hex": .hex, "hexadecimal": .hex, "bin": .binary, "binary": .binary,
        "dec": .decimal, "decimal": .decimal, "decimals": .decimal, "sci": .scientific, "scientific": .scientific,
        "latex": .latex, "tex": .latex, "code": .code, "python": .code,
        "exact": .exact, "fraction": .exact, "fractions": .exact, "frac": .exact,
        "factors": nil, "factor": nil, "factorization": nil, "factorisation": nil, "primes": nil,
    ]

    /// The rest of the line after a verb at its front: "verb 360", "verb360", "Verb (360)", or "verb(360)" when that
    /// call occupies the rest of the line and holds one argument. The final parenthesis can be implicit.
    private static func verb(_ word: Regex<Substring>, in s: String, parens: Bool = true) -> String? {
        guard let m = s.prefixMatch(of: word.ignoresCase()) else { return nil }
        let tail = s[m.range.upperBound...]
        guard let next = tail.first,
              next.isWhitespace || (parens && (next == "(" || tail.prefixMatch(of: /[+\-−.]?\d/) != nil)) else { return nil }
        let rest = tail.trimmingCharacters(in: .whitespaces)
        guard !rest.hasPrefix("(") else {
            guard parens else { return nil }   // int (…) is still the library's integer function.
            // "factor (2 + 3)*4" factors the line; "factor(360) + 1" is a call inside it.
            if let close = closing(rest[...]), close != rest.index(before: rest.endIndex) {
                return next.isWhitespace ? rest : nil
            }
            return singleArgument(rest[...]).map(String.init)
        }
        return rest.isEmpty ? nil : rest
    }

    private static func singleArgument(_ call: Substring, separators: String = ",") -> Substring? {
        let inner = callArguments(call)
        return inner.allSatisfy(\.isWhitespace) || topLevelSeparators(inner, separators: separators) > 0 ? nil : inner
    }

    private static func callArguments(_ call: Substring) -> Substring {
        call[call.index(after: call.startIndex)..<(closing(call) ?? call.endIndex)]
    }

    private static func closing(_ s: Substring) -> String.Index? {
        var depth = 0
        for i in s.indices {
            if s[i] == "(" { depth += 1 } else if s[i] == ")" { depth -= 1; if depth == 0 { return i } }
        }
        return nil
    }

    private static func topLevelSeparators(_ s: Substring, separators: String = ",") -> Int {
        var depth = 0, count = 0
        for ch in s {
            if "([".contains(ch) { depth += 1 } else if ")]".contains(ch) { depth -= 1 } else if separators.contains(ch), depth == 0 { count += 1 }
        }
        return count
    }
}

extension Substring {
    var indicesRange: Range<String.Index> { startIndex..<endIndex }
}
