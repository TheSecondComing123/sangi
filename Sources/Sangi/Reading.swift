import Foundation

/// What was typed, put the way libqalculate reads it: the one place every spelling of a command is handled.
/// Verbs at the front (factor 360, solve x^2 = 4, ∫ 0..1 x^2), targets at the end (255 in hex, 5 ft in cm,
/// 100 C to F), and words libqalculate would otherwise split into units (gcd 12 18, 15% of 80, 5 choose 2).
struct Reading: Equatable {
    var expression: String
    var factor = false            // factor the whole line: 2³ · 3² · 5
    var expand = false            // multiply the whole line out
    var form: AnswerForm?         // asked for in words: 255 to hex, 1/3 in decimal

    init(_ typed: String, isFunction: (String) -> Bool = { _ in false }) {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)

        // Targets: "… to/in/as/→ hex" picks an answer form, "… to factors" factors.
        if let m = s.wholeMatch(of: /(.+?)\s*(?:\s(?:to|in|as|into)\s|→|->)\s*([A-Za-z]+)\s*/.ignoresCase()) {
            let word = m.2.lowercased()
            if let target = Self.targets[word] {
                s = String(m.1)
                if let target { form = target } else { factor = true }
            } else if ["expanded", "expand", "expansion"].contains(word) {
                s = String(m.1)
                expand = true
            }
        }
        // Only a unit-like suffix can turn "in" (inches) into a conversion.
        if s.firstMatch(of: /\s+to\s+|→|->/.ignoresCase()) == nil,
           let m = s.wholeMatch(of: #/
               (.*\S)\s+(?:in|into|as)\s+
               (\??[\p{L}°%][\p{L}\p{N}°%_]*(?:\s*(?:[/·⋅×*]\s*|\^\s*[+\-−]?)[\p{L}\p{N}°%_]+)* | base\s+\d+)
               /#.ignoresCase()) {
            // Keep inches before a variable or an implicit call like sinx.
            let implicitCall = m.2.wholeMatch(of: /([A-Za-z]{2,})[xyz]/.ignoresCase())
            if m.2.wholeMatch(of: /[xyz]/.ignoresCase()) == nil,
               implicitCall.map({ isFunction(String($0.1)) }) != true {
                s = "\(m.1) to \(m.2)"
            }
        }
        // Temperatures: bare C and F are coulomb and farad to libqalculate.
        if let m = s.wholeMatch(of: /(.*\d)\s*(°\s*)?([CFK])(?:\s+to\s+|\s*(?:→|->)\s*)(°\s*)?([CFK])/.ignoresCase()),
           m.3.uppercased() != m.5.uppercased() || m.2 != nil || m.4 != nil {
            func unit(_ u: Substring) -> String { u.uppercased() == "K" ? "K" : "°" + u.uppercased() }
            s = "\(m.1) \(unit(m.3)) to \(unit(m.5))"
        }

        // "hex 255", "binary 10": a form named before a plain number. hex(ff) still reads ff as hexadecimal.
        if let m = s.wholeMatch(of: /([A-Za-z]+)\s+((?:\d(?:[eE](?=[+\-−]?\d))?|[.\s+\-−*×·⋅\/÷^()!])+)/),
           m.2.contains(where: \.isNumber), let target = Self.targets[m.1.lowercased()] ?? nil {
            s = String(m.2)
            form = form ?? target
        }

        // Verbs at the front, each with every spelling.
        if let rest = Self.verb(/factor(?:s|ize|ise)?/, in: s) { s = rest; factor = true }
        else if let rest = Self.verb(/expand/, in: s) { s = rest; expand = true }
        else if let rest = Self.verb(/solve|simplify|eval(?:uate)?|calc(?:ulate)?|compute/, in: s) { s = rest }
        else if let rest = s.hasPrefix("∫") ? s.dropFirst().trimmingCharacters(in: .whitespaces)
            : Self.verb(/integrate|integral/, in: s) ?? Self.verb(/int/, in: s, parens: false) {
            s = if let b = rest.wholeMatch(of: /(\S+?)\s*\.\.\s*(\S+)\s+(.+)/) { "integrate(\(b.3), \(b.1), \(b.2))" } else { "integrate(\(rest))" }
        }

        // "gcd 12 18", "mean 1 2 3": a name and numbers separated by spaces are its arguments.
        if let m = s.wholeMatch(of: /([A-Za-z]\w*)\s+(.+)/) {
            let args = m.2.split(whereSeparator: \.isWhitespace)
            if args.count > 1, args.allSatisfy({ $0.wholeMatch(of: /[+\-−]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+\-−]?\d+)?/) != nil }),
               isFunction(String(m.1)) {
                s = "\(m.1)(\(args.joined(separator: ", ")))"
            }
        }
        expression = Self.rewriteCalls(s)
    }

    private static func rewriteCalls(_ s: String) -> String {
        s.replacing(#/
            "(?:[^"\\]|\\.)*" | '(?:[^'\\]|\\.)*'
            | (?<degrees>\d)\s*deg(?:rees?)?\b
            | (?<percent>%\s*of\b)
            | (?<left>\([^()]+\)|\d+(?:\.\d+)?(?:e[+\-−]?\d+)?|[\p{L}_]\w*)\s+choose\s+
              (?<right>\([^()]+\)|[+\-−]?\d+(?:\.\d+)?(?:e[+\-−]?\d+)?|[\p{L}_]\w*)
            | (?<prefix>\b|\d)factor(?:s|ize|ise)?\s*\(
            /#.ignoresCase()) { match in
            if let degrees = match.degrees { return "\(degrees)°" }
            if match.percent != nil { return "% × " }
            if let left = match.left, let right = match.right { return "binomial(\(left), \(right))" }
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
    /// parenthesis closes the line and holds one argument. Not a longer word: factorial, integer, expanded.
    private static func verb(_ word: Regex<Substring>, in s: String, parens: Bool = true) -> String? {
        guard let m = s.prefixMatch(of: word.ignoresCase()) else { return nil }
        let tail = s[m.range.upperBound...]
        guard let next = tail.first,
              next.isWhitespace || (parens && (next == "(" || tail.prefixMatch(of: /[+\-−.]?\d/) != nil)) else { return nil }
        let rest = tail.trimmingCharacters(in: .whitespaces)
        guard !rest.hasPrefix("(") else {
            guard parens else { return nil }   // int (…) is still the library's integer function.
            // "factor (2 + 3)*4" factors the line; "factor(360) + 1" is a call inside it.
            guard let close = closing(rest[...]), close == rest.index(before: rest.endIndex) else { return next.isWhitespace ? rest : nil }
            return singleArgument(rest[...]).map(String.init)
        }
        return rest.isEmpty ? nil : rest
    }

    private static func singleArgument(_ call: Substring) -> Substring? {
        guard let close = closing(call) else { return nil }
        let inner = call[call.index(after: call.startIndex)..<close]
        return inner.allSatisfy(\.isWhitespace) || topLevelComma(inner) ? nil : inner
    }

    private static func closing(_ s: Substring) -> String.Index? {
        var depth = 0
        for i in s.indices {
            if s[i] == "(" { depth += 1 } else if s[i] == ")" { depth -= 1; if depth == 0 { return i } }
        }
        return nil
    }

    private static func topLevelComma(_ s: Substring) -> Bool {
        var depth = 0
        for ch in s {
            if "([".contains(ch) { depth += 1 } else if ")]".contains(ch) { depth -= 1 } else if ch == ",", depth == 0 { return true }
        }
        return false
    }
}
