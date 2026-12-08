import Foundation

enum SolveDomain: Equatable, Sendable { case real, complex }

enum LineIntent: Equatable, Sendable {
    case evaluate, assign(name: String, rhs: Substring), solve(target: String?, domain: SolveDomain), compare

    var id: String {
        switch self {
        case .evaluate: "evaluate"
        case .assign: "assign"
        case .solve: "solve"
        case .compare: "compare"
        }
    }
}

struct ScopeRegion: Equatable {
    enum Kind { case solveTarget, calculusVariable, sumIndex, freeParameter }
    let range: Range<String.Index>
    let binder: String?
    let kind: Kind
    var binding: String.Index?
    var eliminatesBinder = false
    var quotedBinder = false

    /// Walk the lexical scopes in source order, including nested declarations of the same name.
    struct Cursor {
        private struct Boundary {
            let position: String.Index
            let enters: Bool
            let region: ScopeRegion
        }

        private let boundaries: [Boundary]
        private var next = 0
        private(set) var binders: [String: [ScopeRegion]] = [:]
        private(set) var contextual = 0

        init(_ scopes: [ScopeRegion]) {
            boundaries = scopes.flatMap {
                [Boundary(position: $0.range.lowerBound, enters: true, region: $0),
                 Boundary(position: $0.range.upperBound, enters: false, region: $0)]
            }.sorted {
                if $0.position != $1.position { return $0.position < $1.position }
                if $0.enters != $1.enters { return !$0.enters }
                return $0.enters ? $0.region.range.upperBound > $1.region.range.upperBound
                    : $0.region.range.lowerBound > $1.region.range.lowerBound
            }
        }

        mutating func advance(to index: String.Index) {
            while next < boundaries.count, boundaries[next].position <= index {
                let boundary = boundaries[next]
                if let name = boundary.region.binder {
                    if boundary.enters { binders[name, default: []].append(boundary.region) }
                    else { binders[name]?.removeLast() }
                } else {
                    contextual += boundary.enters ? 1 : -1
                }
                next += 1
            }
        }
    }
}

/// What was typed, put the way libqalculate reads it: the one place every spelling of a command is handled.
/// Verbs at the front (factor 360, solve x^2 = 4, ∫ 0..1 x^2), targets at the end (255 in hex, 5 ft in cm,
/// 100 C to F), and words libqalculate would otherwise split into units (gcd 12 18, 15% of 80, 5 choose 2).
struct Reading: Equatable {
    struct WordSpan: Equatable, Codable, Sendable {
        enum Kind: String, Codable, Sendable { case filler, formWord, temporal, symbol, authoredUnit }
        var range: NSRange
        let kind: Kind
    }

    var wordSpans: [WordSpan] = []
    var contextualForm: String?
    var collectVariable: String?
    var primeAlias = false
    var infoNote: String?
    var draftTarget = false
    var isDefiniteCalculus: Bool {
        guard let call = expression.prefixMatch(of: /(?:sum|product|integral|integrate|limit|lim|maclaurin)\s*\(/.ignoresCase()),
              let close = Self.closing(expression[expression.index(before: call.range.upperBound)...]),
              Self.trimmed(expression[expression.index(after: close)...]).isEmpty
        else { return false }
        return call.0.lowercased().hasPrefix("lim") || Self.split(expression[call.range.upperBound..<close], on: ",").count >= 3
    }
    enum ScalarNotation: Equatable, Sendable {
        case none, exact, scientific, decimal
    }

    static let previewLimit = 512
    private static var derivativePhrase: Regex<(Substring, Substring, Substring?)> {
        /(?:derivative\s+of\s+|differentiate\s+)(.+?)(?:\s+with\s+respect\s+to\s+([\p{L}_][\p{L}\p{Nd}_]*))?/.ignoresCase()
    }
    static var token: Regex<Substring> {
        #/\d+['′]\d{1,2}["″]|"(?:[^"\\]|\\.)*(?:"|$)|'(?:[^'\\]|\\.)*(?:'|$)|0(?:[xX](?:[0-9a-fA-F]+(?:\.(?!\.)[0-9a-fA-F]*)?|\.[0-9a-fA-F]+)(?:[pP][+−-]?[0-9]+)?|[bB](?:[01]+(?:\.(?!\.)[01]*)?|\.[01]+)|[oO](?:[0-7]+(?:\.(?!\.)[0-7]*)?|\.[0-7]+))|(?:\b[0-9]+\.[0-9]*|\B\.[0-9]+)(?:\([0-9]+\)|¯[0-9]+|\s+[rR][eE][pP][eE][aA][tT][iI][nN][gG]\s+[0-9]+(?![0-9\p{L}_.]))|(?:\d+(?:['’]\d{3}(?!\d))*(?:\.(?!\.)\d*)?|\.\d+)(?:[eE][+\-−]?\d+)?|[\p{L}_][\p{L}\p{Nd}_]*|\*\*|->|\.\.(?!\.)|\s+|./#
            .wordBoundaryKind(.simple)
    }
    private static let repetendLimit = 1_000

    // Repetend spellings are single tokens. Keep the authored decimal
    // through intent and notation selection, then expand it at the engine boundary.
    static func repetendParts(_ token: Substring) -> (head: Substring, period: Substring)? {
        guard token.first?.isNumber == true || token.first == ".",
              let mark = token.firstIndex(where: { $0 == "(" || $0 == "¯" || $0.isWhitespace }),
              token[..<mark].contains(".") else { return nil }
        if token[mark].isWhitespace {
            guard let suffix = token[mark...].wholeMatch(of: /\s+repeating\s+([0-9]+)/.ignoresCase()) else { return nil }
            return (token[..<mark], suffix.1)
        }
        let tail = token[token.index(after: mark)...]
        return (token[..<mark], token[mark] == "(" ? tail.dropLast() : tail)
    }

    static func mayContainRepetend(_ source: String) -> Bool {
        source.contains(".") && (source.contains(")") || source.contains("¯") ||
                                 source.range(of: "repeating", options: .caseInsensitive) != nil)
    }

    static func exactRepetend(_ token: Substring) -> String? {
        guard let (head, period) = repetendParts(token), let dot = head.firstIndex(of: ".") else { return nil }
        let fractionalDigits = head[head.index(after: dot)...].utf8.count
        let prefix = head.utf8.filter { $0 != 46 }
        var digits = prefix + period.utf8
        // Subtract the nonrepeating prefix from the digits through one full period.
        // Pass a numeric ratio so a unit denominator does not look like symbolic algebra.
        var subtrahend = prefix.reversed().makeIterator()
        var borrow = 0
        for index in digits.indices.reversed() {
            let difference = Int(digits[index]) - Int(subtrahend.next() ?? 48) - borrow
            borrow = difference < 0 ? 1 : 0
            digits[index] = UInt8(48 + difference + 10 * borrow)
        }
        let numerator = String(decoding: digits.drop(while: { $0 == 48 }), as: UTF8.self)
        let denominator = String(repeating: "9", count: period.utf8.count) + String(repeating: "0", count: fractionalDigits)
        return "(\(numerator.isEmpty ? "0" : numerator)/\(denominator))"
    }

    private static func repetendIssue(in source: String, tokens: [Regex<Substring>.Match],
                                      context: ((String.Index) -> Character?)? = nil) -> InputDiagnostic? {
        let checkEllipsis = source.contains("...") || source.contains("…")
        for (i, token) in tokens.enumerated() {
            if let (head, period) = repetendParts(token.0) {
                if head.utf8.count - 1 + period.utf8.count > repetendLimit {
                    return .issue("Use at most \(repetendLimit) digits in a repeating decimal", in: source, on: token.range)
                }
                if let context, i + 2 < tokens.count, context(token.range.lowerBound) != "[",
                   tokens[i + 1].0.allSatisfy(\.isWhitespace), tokens[i + 2].0.first?.isNumber == true {
                    let gap = tokens[i + 1].range
                    return .issue("Missing operator", in: source, on: gap, replacing: gap,
                                  with: " × ", label: "Add an operator", example: "×")
                }
            }
            if checkEllipsis, token.0.wholeMatch(of: /(?:[0-9]+)?\.[0-9]+/) != nil {
                let suffix = source[token.range.upperBound...].drop(while: \.isWhitespace)
                let length = suffix.hasPrefix("...") ? 3 : suffix.hasPrefix("…") ? 1 : 0
                guard length > 0 else { continue }
                let end = suffix.index(suffix.startIndex, offsetBy: length)
                let tail = suffix[end...].drop(while: \.isWhitespace)
                // An explicit right endpoint is the calculator's range syntax.
                guard tail.isEmpty || tail.first.map({ "),];}".contains($0) }) == true
                        || tail.prefixMatch(of: /(?:to|in|as|into)\b/.ignoresCase()) != nil else { continue }
                return .issue("Mark the repeating digits, e.g. 0.1(6)", in: source, on: suffix.startIndex..<end)
            }
        }
        return nil
    }
    static var name: Regex<Substring> { /[\p{L}_][\p{L}\p{Nd}_]*/ }
    static var derivative: Regex<(Substring, Substring?, Substring?, Substring?, Substring?, Substring?)> {
        /(?:d([¹²³⁴⁵⁶⁷⁸⁹]*)\/d(\p{L})[¹²³⁴⁵⁶⁷⁸⁹]*|∂\/∂(\p{L}))(?:(?:\s+|(?=\())(.+?)(?:\s+at\s+(?:\p{L}\s*=\s*)?(.+))?)?/
    }
    static func isBareDerivative(_ source: String) -> Bool {
        source.trimmingCharacters(in: .whitespacesAndNewlines)
            .wholeMatch(of: derivative).map { $0.4 == nil } == true
    }

    static var integralBounds: Regex<(Substring, Substring, Substring, Substring)> {
        /^(?:∫\s*|(?:int|integral|integrate)\s+)(\S+?)\s*\.\.\s*(\S+)\s+(.+)/.ignoresCase()
    }

    static var antiderivative: Regex<(Substring, Substring, Substring)> {
        /(?:∫\s*|(?:integrate|integral|int)\s+)(.+?)\s+d(\p{L})/.ignoresCase()
    }

    static func differential(_ source: Substring) -> (integrand: Substring, variable: Substring) {
        guard let end = source.firstMatch(of: /\s+d(\p{L})$/) else { return (source, "") }
        return (source[..<end.range.lowerBound], end.1)
    }

    static func plotVariable(in source: Substring) -> String {
        let letters = names(in: String(source)).filter { $0.count == 1 && !["e", "i", "π"].contains($0) }
        return letters.count == 1 ? letters.first ?? "x" : "x"
    }

    static func assignmentIntent(in input: String) -> LineIntent? {
        guard let equals = input.firstIndex(where: { $0 == "=" || $0 == "＝" }) else { return nil }
        let lhs = normalizedCharacters(String(input[..<equals]))
        guard let match = lhs.wholeMatch(of: /\s*([\p{L}_][\p{L}\p{Nd}_]*)\s*/) else { return nil }
        let normalized = normalizedCharacters(input)
        let end = conversions(in: normalized).first?.lowerBound ?? normalized.endIndex
        let equation = String(Self.trimmed(normalized[..<end]))
        guard equation.firstMatch(of: Words.equationField) == nil else { return nil }
        let syntax = Relations(equation)
        guard syntax.equalities.count == 1, !syntax.compares, syntax.target == nil else { return nil }
        // Keep the right-hand side's original offsets for Engine's diagnostics.
        return .assign(name: String(match.1), rhs: input[input.index(after: equals)...])
    }

    static func assignment(in input: String) -> (name: String, source: String)? {
        guard case let .assign(name, rhs)? = assignmentIntent(in: input) else { return nil }
        return (name, String(rhs))
    }

    private struct Relations {
        var equalities: [Range<String.Index>] = []
        var compares = false
        var target: (name: String, range: Range<String.Index>)?
        var bracketDraft = false

        init(_ source: String, bracket: Bool = false) {
            guard bracket || source.contains(where: { "=<>≤≥≠".contains($0) }) ||
                  source.range(of: " for ", options: .caseInsensitive) != nil else { return }
            var depth = 0
            var rangePhrase = false, rangeClause = false
            for match in source.matches(of: Reading.token) {
                switch match.0 {
                case "(", "[", "{": depth += 1
                case ")", "]", "}": depth -= 1
                case "," where depth == 0 && rangePhrase: rangeClause = true
                case "=" where depth == 0 && rangeClause:
                    rangeClause = false
                    rangePhrase = false
                case "=" where depth == 0:
                    let start = match.range.lowerBound
                    let before = start == source.startIndex ? nil : source[source.index(before: start)]
                    let after = source[match.range.upperBound...].first
                    if before.map({ "=<>!".contains($0) }) == true || after == "=" {
                        compares = true
                    } else { equalities.append(match.range) }
                case "<", ">", "≤", "≥", "≠":
                    guard depth == 0 else { continue }
                    if match.0 == "<" || match.0 == ">" {
                        let previous = match.range.lowerBound == source.startIndex ? nil : source[source.index(before: match.range.lowerBound)]
                        if previous == match.0.first || source[match.range.upperBound...].first == match.0.first { continue }
                    }
                    compares = true
                default:
                    if depth == 0, match.0.first == "Σ" || match.0.first == "Π" { rangePhrase = true }
                    if bracket, depth == 0, match.0.lowercased() == "on",
                       match.range.lowerBound != source.startIndex,
                       source[source.index(before: match.range.lowerBound)].isWhitespace,
                       let before = source[..<match.range.lowerBound].last(where: { !$0.isWhitespace }),
                       before.isLetter || before.isNumber || ")]}'\"".contains(before) {
                        let tail = Reading.trimmed(source[match.range.upperBound...])
                        bracketDraft = bracketDraft || tail.isEmpty || tail.first == "["
                    }
                    if depth == 0, match.0.lowercased() == "for", match.range.lowerBound != source.startIndex,
                       source[source.index(before: match.range.lowerBound)].isWhitespace,
                       let tail = source[match.range.upperBound...].wholeMatch(of: /\s+([\p{L}_][\p{L}\p{Nd}_]*)\s*(?:\s+over\s+\S+)?\s*/.ignoresCase()) {
                        target = (String(tail.1), match.range.lowerBound..<tail.1.endIndex)
                    }
                }
            }
        }
    }

    private static func ungroup(_ text: Substring) -> Substring {
        var body = trimmed(text)
        while body.first == "(", closing(body) == body.indices.last {
            body = trimmed(body.dropFirst().dropLast())
        }
        return body
    }

    static func isCall(_ input: String, after index: String.Index) -> Bool {
        input[index...].first { !$0.isWhitespace } == "("
    }

    static func endsWithSolveTarget(_ source: String) -> Bool {
        guard source.range(of: " for ", options: .caseInsensitive) != nil else { return false }
        return Relations(source).target?.range.upperBound == source.endIndex
    }

    static func hasDisplayConnector(_ source: String) -> Bool {
        !solveAwareConversions(in: source, body: source[...]).isEmpty ||
            endsWithSolveTarget(source) || Words.subjectPrefix(in: trimmed(source[...])) != nil ||
            source.range(of: " with respect to ", options: .caseInsensitive) != nil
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
    var rewrite: Words.Rewrite?
    var expand = false            // multiply the whole line out
    var form: AnswerForm?         // asked for in words: 255 to hex, 1/3 in decimal
    var formConflict = false
    var writtenForm: FormID?
    var mixedUnits: MixedUnits?
    var measuredConstant: MeasuredConstant?
    var machineWord: MachineWord?
    var codeLanguage: CodeLanguage?
    var validateXOR = false
    var missingModulus = false
    var logReading: String?
    var diagnostic: InputDiagnostic?
    var unfinished = false
    var baseTitle: String?
    var intent: LineIntent = .evaluate
    var solving: Bool { if case .solve = intent { true } else { false } }
    var scopes: [ScopeRegion] = []
    var complex = false
    var factorField = false
    var nonRealField = false
    var plotLabels: [String] = []
    var authoredAngles: [Range<String.Index>: String] = [:]
    var implicitDegrees = false
    var percentStart: String?
    var precision: FormRequest.Parameter?
    var scalarNotation: ScalarNotation = .none

    static let unitAliases = ["lbs": "lb", "kgs": "kg", "mins": "min", "yrs": "yr",
                              "sec": "s", "secs": "s", "mo": "month", "sqft": "ft^2", "degc": "°C", "degf": "°F"]

    // A conversion word can also be an inch or an electrical unit. Split only at top level.
    static func solveAwareConversions(in input: String, body: Substring,
                                      isFunction: (String) -> Bool = { _ in false }) -> [Range<String.Index>] {
        let cuts = conversions(in: input, range: body.indicesRange, isFunction: isFunction)
        guard !cuts.isEmpty else { return cuts }
        let equality = body.contains("=")
        let prefix = equality ? Words.subjectPrefix(in: body) : nil
        let terms = equality ? body.firstMatch(of: /\s+in\s+terms\s+of\s+/.ignoresCase()) : nil
        let derivative = body.prefixMatch(of: /(?:derivative\s+of|differentiate)\s+/.ignoresCase()) != nil
        let respect = derivative ? body.firstMatch(of: /\s+with\s+respect\s+to\s+/.ignoresCase()) : nil
        return cuts.filter {
            prefix?.range.contains($0.lowerBound) != true && terms?.range.contains($0.lowerBound) != true &&
                respect?.range.contains($0.lowerBound) != true
        }
    }

    static func conversions(in input: String, range: Range<String.Index>? = nil,
                            isFunction: (String) -> Bool = { _ in false }) -> [Range<String.Index>] {
        let body = range.map { input[$0] } ?? input[...]
        let command = body.prefixMatch(of: Words.leadingFiller).map { body[$0.range.upperBound...] } ?? body
        let distancePrefix = command.prefixMatch(of: Words.distancePrefix)
        let comma = body.lastIndex(of: ",").flatMap { index in
            Words.commaForm(trimmed(body[body.index(after: index)...])) ? index : nil
        }
        var tokens = body.matches(of: token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        let end: String.Index
        if let comma, tokens.last(where: { $0.range.lowerBound <= comma })?.range.lowerBound == comma,
           comma != body.startIndex, isTopLevelEnd(body[..<comma]) {
            end = comma
            tokens.removeLast(tokens.reversed().prefix { $0.range.lowerBound >= comma }.count)
        } else { end = body.endIndex }
        var depth = 0
        var cuts: [Range<String.Index>] = []
        var start = body.startIndex
        var needsDistanceSeparator = distancePrefix != nil
        for (i, match) in tokens.enumerated() {
            let word = match.0.lowercased()
            if ["(", "[", "{"].contains(word) { depth += 1 }
            if [")", "]", "}"].contains(word) { depth -= 1 }
            guard depth == 0, i > 0, match.range.lowerBound > start else { continue }
            let previous = tokens[i - 1]
            let next = i + 1 < tokens.count ? tokens[i + 1] : nil
            guard Words.connectors.contains(word) else { continue }
            if needsDistanceSeparator, word == "to", let distancePrefix,
               match.range.lowerBound >= distancePrefix.range.upperBound,
               input[input.index(before: match.range.lowerBound)].isWhitespace,
               match.range.upperBound == end || input[match.range.upperBound].isWhitespace {
                needsDistanceSeparator = false
                continue
            }
            if word == "to", previous.0.lowercased() == "product", "sum".hasPrefix(next?.0.lowercased() ?? ""),
               ["", "a", "an", "the"].contains(Words.spelling(trimmed(body[start..<previous.range.lowerBound]))) { continue }
            if !Words.arrows.contains(word) {
                guard input[input.index(before: match.range.lowerBound)].isWhitespace,
                      next == nil || input[match.range.upperBound].isWhitespace else { continue }
                if word == "in" {
                    if !cuts.isEmpty, previous.0.lowercased() == "and", i >= 2,
                       tokens[i - 2].0.lowercased() == "ft" { continue }
                    if let next, input[next.range.lowerBound...].prefixMatch(of: /(?:(?:a|an|the)\s+)?product\s+to\s+sum\b/.ignoresCase()) != nil {
                        cuts.append(match.range)
                        start = next.range.lowerBound
                        continue
                    }
                    if next == nil, !cuts.isEmpty, ["ft", "yd", "mi"].contains(previous.0) { continue }
                    if next == nil, (previous.0.first?.isNumber == true || [")", "]"].contains(previous.0)) {
                        let head = trimmed(body[..<match.range.lowerBound]).suffix(64)
                        let unitPower = head.firstMatch(of: /\p{L}\s*(?:(?:\^|\*\*)\s*\(?\s*[+−-]?\d+\)?|[²³])$/) != nil
                        if !unitPower { continue }
                    }
                    if let next {
                        let targetEnd = tokens.dropFirst(i + 2).prefix(8).first {
                            Words.connectors.contains($0.0.lowercased())
                        }?.range.lowerBound ?? end
                        let target = trimmed(input[next.range.lowerBound..<targetEnd])
                        if Words.precision(target, defaultPlaces: MathOptions().decimalPlaces) != nil {
                            cuts.append(match.range)
                            start = next.range.lowerBound
                            continue
                        }
                        if ["/", "∕", "×", "*", "^", ")", "%", "→", "->", "to", "as", "into"].contains(next.0.lowercased()) { continue }
                        if next.0 == "+", previous.0.first?.isNumber == true { continue }
                        if next.0 == "-", previous.0.first?.isNumber == true,
                           i + 2 < tokens.count, tokens[i + 2].0.first?.isNumber == true { continue }
                        if previous.0.first?.isNumber == true, next.0.first?.isNumber == true, i + 2 < tokens.count,
                           tokens[i + 2].0.wholeMatch(of: name) != nil { continue }
                        if cuts.isEmpty, !isForm(next.0), next.0.lowercased() != "base" {
                            let text = String(next.0)
                            if isCall(input, after: next.range.upperBound) || isFunction(text) { continue }
                            if Words.correction(for: next.0) == nil,
                               ["x", "y", "z"].contains(text) ||
                                (text.count > 2 && "xyz".contains(text.last!) && isFunction(String(text.dropLast()))) { continue }
                        }
                        if next.0.lowercased() == "in", i + 2 < tokens.count {
                            let following = tokens[i + 2].0.lowercased()
                            let sourceEndsInInches = previous.0.first?.isNumber == true &&
                                (following == "in" || Words.participles.contains(following))
                            if sourceEndsInInches || !Words.connectors.contains(following) &&
                                !["/", "∕", "×", "*", "^", "**"].contains(following) &&
                                !Words.participles.contains(following) { continue }
                        }
                    }
                }
            }
            cuts.append(match.range)
            start = next?.range.lowerBound ?? input.endIndex
        }
        if end != body.endIndex { cuts.append(end..<body.index(after: end)) }
        return cuts
    }

    static func trimmed(_ text: Substring) -> Substring {
        let start = text.firstIndex { !$0.isWhitespace } ?? text.endIndex
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return text[start...] }
        return text[start...last]
    }

    static func percentChange(in input: String) -> (start: Substring, end: Substring)? {
        guard !input.isEmpty,
              let command = input.prefixMatch(of: /\s*(?:%\s*|percent\s+)change\b(?:\s+from\b)?\s*/.ignoresCase())
        else { return nil }
        let operands = String(input[command.range.upperBound...])
        let leading = operands.prefixMatch(of: /^(?:→|->|to\b)/.ignoresCase())?.range
        let cut = leading ?? conversions(in: operands).first { ["to", "→", "->"].contains(operands[$0].lowercased()) }
        guard let cut else { return (trimmed(operands[...]), "") }
        return (trimmed(operands[..<cut.lowerBound]), trimmed(operands[cut.upperBound...]))
    }

    static func openMatrix(_ input: String) -> Bool {
        guard input.contains("[") || input.contains("［") else { return false }
        let input = normalizedCharacters(input)
        var depth = 0
        for token in input.matches(of: Self.token) {
            if token.0 == "[" { depth += 1 }
            if token.0 == "]" { depth -= 1 }
        }
        return depth > 0
    }

    enum MatrixPaste {
        case input(String)
        case error(String)
    }

    static func matrixPaste(_ input: String) -> MatrixPaste? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let zero = text.wholeMatch(of: #/\\\{0\\\}\\quad\\text\{\(ambient dimension ([0-9]{1,2})\)\}/#),
           let dimension = Int(zero.1), (1...32).contains(dimension) {
            return .input("nullspace(identity(\(dimension)))")
        }
        let latex = text.replacingOccurrences(of: #"\left["#, with: "").replacingOccurrences(of: #"\right]"#, with: "")
        let cells: [[Substring]]
        let groupedNumber = /[+−-]?\d{1,3}(?:,\d{3})+(?:\.\d+)?(?:[Ee][+−-]?\d+)?/
        let decimalComma = /[+−-]?\d+,\d+(?:[Ee][+−-]?\d+)?/
        if text.wholeMatch(of: decimalComma) != nil { return nil } // scalar paste uses the inline number diagnostic
        var determinant = false
        var spreadsheet = false
        var symbolic = false
        var explicitMatrix = false
        if let m = latex.wholeMatch(of: #/\\begin\{([bBpPvV]?matrix|array)\}(?:\{[lcr|]+\})?([\s\S]+?)\\end\{([bBpPvV]?matrix|array)\}/#),
           m.1 == m.3 {
            determinant = m.1 == "vmatrix"
            symbolic = true
            explicitMatrix = true
            let body = m.2.replacing(#/\\frac\{([^{}]+)\}\{([^{}]+)\}/#) { "(\($0.1))/(\($0.2))" }
                .replacing(#/\\sqrt\{([^{}]+)\}/#) { "√(\($0.1))" }
                .replacingOccurrences(of: #"\pi"#, with: "π")
            var rows = body.components(separatedBy: #"\\"#)
            if rows.last?.allSatisfy(\.isWhitespace) == true { rows.removeLast() }
            cells = rows.map { $0.split(separator: "&", omittingEmptySubsequences: false) }
        } else {
            let numpy = text.wholeMatch(of: /(?:(?:np\.)?array)\(\s*(\[[\s\S]*\])\s*(?:,\s*dtype\s*=\s*[^)]+)?\s*\)/)
            let array = numpy?.1 ?? text[...]
            if let m = array.wholeMatch(of: /\[(\s*\[[^\[\]]+\](?:\s*,?\s*\[[^\[\]]+\])*\s*)\]/) {
                explicitMatrix = true
                cells = m.1.matches(of: /\[([^\[\]]+)\]/).map { row in
                    row.1.contains(",") ? Self.split(row.1, on: ",") : row.1.split(whereSeparator: \.isWhitespace)
                }
            } else if numpy != nil {
                cells = [Self.split(array.dropFirst().dropLast(), on: ",")]
            } else {
                let rows = input.trimmingCharacters(in: .newlines).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                let sheet = input.contains("\t") || rows.count > 1 && rows.allSatisfy {
                    let cell = Self.trimmed($0)
                    return cell.isEmpty || cell.wholeMatch(of: groupedNumber) != nil
                        || cell.wholeMatch(of: decimalComma) != nil
                        || cell.wholeMatch(of: /[+−-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[Ee][+−-]?\d+)?/) != nil
                }
                guard sheet else { return nil }
                spreadsheet = true
                cells = rows.map { $0.split(separator: "\t", omittingEmptySubsequences: false) }
            }
        }
        guard let width = cells.first?.count, width > 0 else { return .error("Empty pasted matrix") }
        var rows: [String] = []
        for (row, columns) in cells.enumerated() {
            if let empty = columns.firstIndex(where: { Self.trimmed($0).isEmpty }) {
                return .error("Empty cell in the pasted matrix (row \(row + 1), column \(empty + 1))")
            }
            var entries: [String] = []
            for (column, cell) in columns.enumerated() {
                let entry = Self.trimmed(cell)
                if spreadsheet, entry.wholeMatch(of: groupedNumber) != nil {
                    entries.append(entry.replacingOccurrences(of: ",", with: ""))
                } else if spreadsheet, entry.wholeMatch(of: decimalComma) != nil {
                    let fix = entry.replacingOccurrences(of: ",", with: ".")
                    return .error("Use a decimal point · Change to `\(fix)` (row \(row + 1), column \(column + 1))")
                } else if entry.wholeMatch(of: /\p{L}+/) != nil, !["π", "pi", "e", "i", "infinity"].contains(entry) {
                    guard symbolic else { return .error("Text in the pasted matrix (row \(row + 1), column \(column + 1))") }
                    entries.append("\"\(entry)\"")
                } else {
                    entries.append(String(entry))
                }
            }
            if columns.count != width { return .error("Pasted matrix rows have different lengths") }
            rows.append(entries.joined(separator: ", "))
        }
        let matrix = width == 1 && rows.count > 1 || explicitMatrix && rows.count == 1
            ? "[" + rows.map { "[\($0)]" }.joined(separator: ", ") + "]"
            : "[" + rows.joined(separator: "; ") + "]"
        return .input(determinant ? "det(\(matrix))" : matrix)
    }

    static func split(_ source: Substring, on separator: Character) -> [Substring] {
        var depth = 0
        var parts: [Substring] = []
        var start = source.startIndex
        for token in source.matches(of: Self.token) {
            switch token.0 {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case String(separator) where depth == 0:
                parts.append(Self.trimmed(source[start..<token.range.lowerBound]))
                start = token.range.upperBound
            default: break
            }
        }
        parts.append(Self.trimmed(source[start...]))
        return parts
    }

    private static func startsNumber(_ index: String.Index, in source: String) -> Bool {
        guard index > source.startIndex else { return true }
        let previous = source[source.index(before: index)]
        return !previous.isLetter && !previous.isNumber && previous != "_" && previous != "."
    }

    private static let lookalikes: [Unicode.Scalar: Unicode.Scalar] = [
        "∗": "*", "✕": "×", "º": "°", "˚": "°", "—": "−", "٫": "."
    ]

    // Keep line breaks distinct from digit grouping while drawing pasted math on one line.
    // Unlike a newline, an en space is safe to insert directly in the field editor.
    static func singleLine(_ input: String) -> String {
        guard input.contains(where: \.isNewline) else { return input }
        var result = ""
        for character in input {
            if character.isNewline { result += String(repeating: " ", count: character.utf16.count) }
            else { result.append(character) }
        }
        return result
    }

    // Use the same reading in the evaluator and the overlay. Keep UTF-16 offsets for
    // space and operator substitutions. The caller remaps supplementary decimal digits.
    static func normalizedCharacters(_ input: String) -> String {
        guard input.utf8.contains(where: { $0 >= 128 || (9...13).contains($0) }) else { return input }
        var result = ""
        for scalar in singleLine(input).unicodeScalars {
            if scalar == " " {
                result.unicodeScalars.append(scalar)
            } else if scalar.properties.generalCategory == .format || scalar.properties.isWhitespace {
                result += String(repeating: " ", count: scalar.utf16.count)
            } else if let operatorScalar = lookalikes[scalar] {
                result.unicodeScalars.append(operatorScalar)
            } else if (0xFF01...0xFF5E).contains(scalar.value), let halfWidth = Unicode.Scalar(scalar.value - 0xFEE0) {
                result.unicodeScalars.append(halfWidth)
            } else if scalar.properties.numericType == .decimal, let value = scalar.properties.numericValue {
                result += String(Int(value))
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func compactWhitespace(_ source: String) -> (String, [(end: Int, removed: Int)]) {
        guard source.utf16.count > previewLimit,
              source.contains("  ") || source.contains("  ") else { return (source, []) }
        var result = "", runs: [(end: Int, removed: Int)] = []
        var offset = 0
        for match in source.matches(of: token) {
            let text = match.0
            let length = text.utf16.count
            if length > 1, text.allSatisfy(\.isWhitespace) {
                // Preserve a pasted line break if any of the whitespace came from one.
                result += text.contains(" ") ? " " : " "
                offset += 1
                runs.append((offset, length - 1))
            } else {
                result += text
                offset += length
            }
        }
        return (result, runs)
    }

    static func numbers(_ source: String, display: Bool = false,
                        decimalComma: Bool = Locale.current.decimalSeparator == ",") -> (String, InputDiagnostic?) {
        // An apostrophe can group digits, or delimit quoted text.
        let source = source.contains("'") || source.contains("’") ? source.replacing(token) { match in
            guard match.0.first?.isNumber == true, !match.0.hasSuffix("'"),
                  !match.0.hasSuffix("\""), !match.0.hasSuffix("″") else { return String(match.0) }
            return String(match.0.replacing(/['’]/, with: "_"))
        } : source
        let tokens = source.matches(of: token)
        let protected = tokens.compactMap { token -> Range<String.Index>? in
            if token.0.hasPrefix("\"") || token.0.hasPrefix("'") || token.0.prefixMatch(of: /0[xXbBoO]/) != nil {
                return token.range
            }
            // Grouping separators can still belong to the decimal head.
            if let (head, period) = repetendParts(token.0), token.0[head.endIndex].isWhitespace {
                return head.endIndex..<period.endIndex
            }
            return nil
        }
        let context = separatorContexts(in: source, tokens: tokens)
        if let issue = repetendIssue(in: source, tokens: tokens, context: context) { return (source, issue) }
        if source.contains(" "),
           let split = source.matches(of: /(\d)([  ]* [  ]*)(?=\d)/).first(where: {
               !overlaps($0.range, in: protected)
           }) {
            let gap = split.2.indicesRange
            return (source, .issue("Missing operator", in: source, on: gap, replacing: gap,
                                   with: " × ", label: "Add an operator", example: "×"))
        }
        if let exponent = source.matches(of: /\d[eE][+−-]?\d+([_ ]+)\d/).first(where: {
            let separator = $0.1
            return !overlaps(separator.indicesRange, in: protected)
                && (separator.contains("_") || context(separator.startIndex) != "[")
        }) {
            return (source, .issue("Write the exponent without separators", in: source, on: exponent.1.indicesRange))
        }
        let mixed = source.matches(of: /\b(\d+) +(\d+)\/(\d+)(?![\d.])/).filter { match in
            startsNumber(match.range.lowerBound, in: source) && !overlaps(match.range, in: protected)
                && context(match.range.lowerBound) != "["
        }
        let mixedRanges = mixed.map(\.range)
        let equationCommas: [String.Index]
        if let equations = systemEquations(source[...]) {
            equationCommas = zip(equations, equations.dropFirst()).compactMap {
                source[$0.endIndex..<$1.startIndex].firstIndex(of: ",")
            }
        } else { equationCommas = [] }
        let editable = source.matches(of: /(?:\b\d+(?:(?:[.,_] *| +)\d+)+|\.\d+(?:[.]\d+)+)/).flatMap { m in
            guard startsNumber(m.range.lowerBound, in: source), !overlaps(m.range, in: protected) else {
                return [Regex<Substring>.Match]()
            }
            if equationCommas.contains(where: m.range.contains) {
                return m.0.matches(of: /\d+(?:[._]\d+| +\d+)*/)
                    .filter { !overlaps($0.range, in: mixedRanges) }
            }
            let groups = switch context(m.range.lowerBound) {
            case "[": m.0.matches(of: /\d+(?:[._]\d+)+/)
            case "(": m.0.matches(of: /\d+(?:(?:[._] *| +)\d+)+/)
            default: m.0.matches(of: /.+/)
            }
            return groups.filter { group in
                !overlaps(group.range, in: mixedRanges) && group.0.matches(of: /, +/).count < 2
            }
        }
        var decimalEdits: [Range<String.Index>: String] = [:]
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
            if decimalComma {
                let commas = separators.filter { m.0[$0] == "," }
                if let comma = commas.first {
                    let decimalMarks = (commas + dots).sorted()
                    if decimalMarks.count > 1 {
                        let extra = decimalMarks[1]
                        return (source, .issue("Use a decimal separator once", in: source, on: extra..<source.index(after: extra)))
                    }
                    let fraction = m.0[m.0.index(after: comma)...]
                    let integer = m.0[..<comma].split(whereSeparator: { "_ ".contains($0) })
                    guard fraction.allSatisfy(\.isNumber), integer.dropFirst().allSatisfy({ $0.count == 3 }) else {
                        return (source, .issue("Group digits before the decimal separator", in: source, on: m.range))
                    }
                    if source[m.range.upperBound...].prefixMatch(of: /\([0-9]+\)|¯[0-9]+/) != nil {
                        let mark = comma..<source.index(after: comma)
                        return (source, .issue("Use a decimal point for repeating decimals", in: source,
                                               on: mark, replacing: mark, with: "."))
                    }
                    decimalEdits[m.range] = integer.joined() + "." + fraction
                    continue
                }
            }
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
        for m in editable { edits.append((m.range, decimalEdits[m.range] ?? m.0.filter { !",_ ".contains($0) })) }
        if !display {
            for m in mixed { edits.append((m.range, "(\(m.1) + \(m.2)/\(m.3))")) }
        }
        var head = source.startIndex, result = ""
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            result += source[head..<range.lowerBound]
            result += replacement
            head = range.upperBound
        }
        result += source[head...]
        let resultTokens = edits.isEmpty ? tokens : result.matches(of: token)
        if !edits.isEmpty, let issue = repetendIssue(in: result, tokens: resultTokens) {
            return (source, .issue(issue.message ?? "Invalid repeating decimal", in: source))
        }
        let literal = resultTokens.filter {
            $0.0.hasPrefix("\"") || $0.0.hasPrefix("'") || $0.0.prefixMatch(of: /0[xXbBoO]/) != nil
        }.map(\.range)
        result = result.replacing(/(?<left>\d)[ \t]*[xX][ \t]*(?=\d)/) { m in
            overlaps(m.range, in: literal) ? String(m.0) : "\(m.left) \(display ? "✕" : "×") "
        }
        return (result.replacingOccurrences(of: " ", with: " "), nil)
    }

    private static func overlaps(_ range: Range<String.Index>, in spans: [Range<String.Index>]) -> Bool {
        var lower = 0, upper = spans.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if spans[middle].upperBound <= range.lowerBound { lower = middle + 1 }
            else { upper = middle }
        }
        return lower < spans.count && spans[lower].lowerBound < range.upperBound
    }

    private static func separatorContexts(in input: String, tokens: [Regex<Substring>.Match]) -> (String.Index) -> Character? {
        // Bare plot curves use the same comma rules as function arguments.
        let initial: Character? = input.prefixMatch(of: /\s*plot\s/.ignoresCase()) == nil ? nil : "("
        var frames = [initial]
        var changes = [(input.startIndex, initial)]
        var previous: Substring = ""
        for token in tokens where !token.0.allSatisfy(\.isWhitespace) {
            switch token.0 {
            case "[", "{": frames.append("[")
            case "(": frames.append(previous.wholeMatch(of: name) == nil ? frames.last ?? nil : "(")
            case ")", "]", "}": if frames.count > 1 { frames.removeLast() }
            default: break
            }
            let current = frames.last ?? nil
            if current != (changes.last?.1 ?? nil) { changes.append((token.range.upperBound, current)) }
            previous = token.0
        }
        return { index in
            var lower = 0, upper = changes.count
            while upper - lower > 1 {
                let middle = (lower + upper) / 2
                if changes[middle].0 <= index { lower = middle }
                else { upper = middle }
            }
            return changes[lower].1
        }
    }

    static func isIncompleteNumber(_ source: String) -> Bool {
        guard source.contains(where: { "eExXbBoO".contains($0) }),
              let m = source.firstMatch(of: /\b(?:(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+−-]|E)|0[xXbBoO])\s*$/),
              startsNumber(m.range.lowerBound, in: source) else { return false }
        return !source.matches(of: token).contains { $0.0.hasPrefix("\"") && $0.range.overlaps(m.range) }
    }

    /// While a conversion target is missing, only the left-hand expression is ready to evaluate.
    static func pendingConversionSource(in input: String) -> String? {
        guard let end = input.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let tail = input[...end]
        guard tail.last == "→" || tail.hasSuffix("->") ||
              tail.suffix(5).firstMatch(of: /\s(?:to|in|as|into)$/.ignoresCase()) != nil,
              percentChange(in: input) == nil, let last = conversions(in: input).last,
              input[last.upperBound...].allSatisfy(\.isWhitespace) else { return nil }
        let head = input[..<last.lowerBound]
        guard let end = head.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        return String(head[...end])
    }

    static func unitTargets(in input: String, cuts: [Range<String.Index>]? = nil) -> [Substring] {
        let cuts = cuts ?? conversions(in: input)
        return cuts.enumerated().compactMap { i, cut in
            let word = trimmed(input[cut.upperBound..<(i + 1 < cuts.count ? cuts[i + 1].lowerBound : input.endIndex)])
            return word.isEmpty || word != "%" && Words.target(word, after: input[cut]).map({ !$0.nativeUnit }) == true ? nil : word
        }
    }

    static func isTemperatureTarget(_ word: Substring, after source: Substring) -> Bool {
        ["c", "f", "k"].contains(word.lowercased()) &&
            source.firstMatch(of: /(?:[0-9]\s*°?\s*|°)\s*[CFKcfk]\)*$/) != nil
    }

    init(_ input: String, hasAns: Bool = false, isFunction: (String) -> Bool = { _ in false },
         arity: (String) -> Int? = { _ in nil }, math: MathOptions = MathOptions(),
         variables: Set<String> = [], matrixBindings: Set<String> = [], valueKind: (String) -> Int32 = { _ in 0 },
         externalForm: FormID? = nil, allowPartialTargets: Bool = false) {
        implicitDegrees = math.degrees
        let normalizedText = Self.normalizedCharacters(input)
        let (typed, whitespace) = Self.compactWhitespace(normalizedText)
        defer {
            if typed.utf16.count != input.utf16.count, diagnostic != nil || !wordSpans.isEmpty {
                var shortened: [Int] = []
                var offset = 0
                for scalar in input.unicodeScalars {
                    if scalar.utf16.count == 2, scalar.properties.numericType == .decimal {
                        offset += 1
                        shortened.append(offset)
                    } else {
                        offset += scalar.utf16.count
                    }
                }
                func originalPosition(_ position: Int) -> Int {
                    let expanded = position + whitespace.prefix(while: { $0.end <= position }).reduce(0) { $0 + $1.removed }
                    var original = expanded
                    for offset in shortened where offset <= original { original += 1 }
                    return original
                }
                diagnostic = diagnostic?.remapRanges(originalPosition)
                wordSpans = wordSpans.map { span in
                    let start = originalPosition(span.range.location)
                    return WordSpan(range: NSRange(location: start, length: originalPosition(NSMaxRange(span.range)) - start),
                                    kind: span.kind)
                }
            }
        }
        var body = Self.trimmed(typed[...])
        func span(_ text: Substring, _ kind: WordSpan.Kind) -> WordSpan {
            WordSpan(range: NSRange(text.indicesRange, in: typed), kind: kind)
        }
        var s = String(body)
        expression = s
        if s.utf8.count > 4096, s.utf8.dropFirst(s.hasPrefix("-") || s.hasPrefix("−") ? s.first!.utf8.count : 0)
            .allSatisfy({ (48...57).contains($0) }) { return }
        if let issue = InputDiagnostic.pastedText(in: s, isKnown: { variables.contains($0) || isFunction($0) || valueKind($0) != 0 }) {
            diagnostic = issue
            return
        }
        if let issue = Radix.diagnostic(in: typed) {
            diagnostic = issue
            return
        }
        if Self.openMatrix(s) || Self.isBareDerivative(s) { unfinished = true; return }
        if let leading = body.prefixMatch(of: Words.leadingFiller) {
            wordSpans.append(span(leading.1, .filler))
            body = body[leading.range.upperBound...]
        }
        var comparisonQuestion = false
        if body.last == "?", Self.isTopLevelEnd(body) {
            if let leading = body.prefixMatch(of: /(is)\s+/.ignoresCase()) {
                let operand = Self.trimmed(body[leading.range.upperBound...].dropLast())
                let relations = Relations(String(Self.ungroup(operand)))
                if relations.compares || !relations.equalities.isEmpty {
                    wordSpans.append(span(leading.1, .filler))
                    wordSpans.append(span(body.suffix(1), .filler))
                    body = operand
                    comparisonQuestion = true
                }
            } else {
                wordSpans.append(span(body.suffix(1), .filler))
                body = Self.trimmed(body.dropLast())
            }
        }
        s = String(body)
        guard !s.isEmpty else { unfinished = !input.isEmpty; return }
        if body.contains("O"), let remainder = Self.seriesRemainder(in: body) {
            diagnostic = .issue("Use taylor(f, x, a, n) to compute a series", in: typed, on: remainder)
            return
        }
        if body.contains("; 0 if "), body.firstMatch(of: /; 0 if .+ < -?[0-9]+  \([\p{L}_][\p{L}\p{Nd}_]* ∈ ℤ\)$/) != nil {
            diagnostic = .issue("Use sum(f, k=a..b) to compute a closed sum", in: typed, on: body.indicesRange)
            return
        }
        let unavailableCalls = ["samplecov"]
        let lowerSource = s.lowercased()
        if s.contains("N") || unavailableCalls.contains(where: lowerSource.contains) {
            let tokens = body.matches(of: Self.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
            if let i = tokens.indices.first(where: { i in
                guard tokens.indices.contains(i + 1), tokens[i + 1].0 == "(" else { return false }
                if unavailableCalls.contains(tokens[i].0.lowercased()) { return true }
                return tokens[i].0 == "N" && (i == 0 ||
                    tokens[i - 1].0.last.map { !$0.isLetter && !$0.isNumber && !")]".contains($0) } == true)
            }) {
                let word = tokens[i].0
                let message = word == "N" ? "N(…) is unavailable. Use as decimal after an expression" : "Unknown name `\(word)`"
                diagnostic = .issue(message, in: typed, on: tokens[i].range)
                return
            }
        }
        let cuts = Self.solveAwareConversions(in: typed, body: body, isFunction: isFunction)
        let relationSource = cuts.last.flatMap { typed[$0] == "," ? body[..<$0.lowerBound] : nil } ?? body
        let relationText = String(relationSource)
        let authoredRelations = Relations(relationText)
        if authoredRelations.equalities.count > 1, Self.systemEquations(relationSource) == nil {
            diagnostic = .issue("Use == to compare", in: relationText, on: authoredRelations.equalities[1])
                .offset(by: relationSource.startIndex.utf16Offset(in: typed))
            return
        }
        if s.prefixMatch(of: /lim(?:it)?\b(?!\s*\()/.ignoresCase()) != nil,
           s.firstMatch(of: /->|→|\bas\b/) != nil {
            diagnostic = .issue("Write limit(f, x, a)", in: typed)
            return
        }
        if let (start, end) = Self.percentChange(in: s) {
            guard !start.isEmpty, !end.isEmpty else { unfinished = true; return }
            let (a, startIssue) = Self.numbers(String(start))
            let (b, endIssue) = Self.numbers(String(end))
            if let message = (startIssue ?? endIssue)?.message {
                diagnostic = .issue(message, in: typed)
                return
            }
            percentStart = a
            expression = "((\(b)) / (\(a)) - 1) to percent"
            return
        }
        var participle: Substring?
        let finalWord = String(body.reversed().prefix(while: \.isLetter).reversed()).lowercased()
        if Words.participles.contains(finalWord), Self.isTopLevelEnd(body),
           let suffix = body.firstMatch(of: /\s+([\p{L}]+)$/),
           cuts.last.map({ !Self.trimmed(typed[$0.upperBound..<suffix.range.lowerBound]).isEmpty }) ?? true,
           Words.target(Self.trimmed(typed[(cuts.last?.upperBound ?? body.startIndex)..<body.endIndex])) == nil {
            participle = suffix.1
            body = Self.trimmed(body[..<suffix.range.lowerBound])
        }
        let authoredSource = Self.trimmed(body[..<(cuts.first?.lowerBound ?? body.endIndex)])
        let calculus = Self.calculusSyntax(authoredSource, in: typed, variables: variables,
                                           isFunction: isFunction, valueKind: valueKind)
        if calculus.draft { unfinished = true; return }
        if let issue = calculus.issue {
            diagnostic = issue
            if issue.isError { return }
        }
        if let issue = InputDiagnostic.check(typed, cuts: cuts, body: body.indicesRange, hasAns: hasAns, arity: arity,
                                             math: math, binderRanges: calculus.clauses) {
            diagnostic = issue
            if issue.isError { return }
        }
        s = calculus.source
        if let points = Self.distanceOperands(s) {
            s = "distance(\(points.0), \(points.1))"
        }
        var baseTarget: Substring?
        var viewVerb: FormID?
        var verbRange: Range<String.Index>?
        var algebraVerb: String?
        typealias Clause = (id: FormID?, name: String, range: Range<String.Index>?)
        var written: [Clause] = []
        var nativeView: String?
        var roundedOperation = false
        var unitTargets = 0
        var unitAfterForm: Substring?
        func sourceMentionsUnits() -> Bool {
            authoredSource.matches(of: Self.name).contains {
                valueKind(String($0.0)) == 1 && !Self.isCall(typed, after: $0.range.upperBound)
            }
        }
        func record(_ id: FormID?, name: String? = nil, clause: Range<String.Index>? = nil) {
            guard let title = name ?? id.map({ Words.byID[$0]!.canonical }) else { return }
            written.append((id, title, clause))
        }
        let roundOperand = authoredSource.prefixMatch(of: /round\s+(?!\s)/.ignoresCase()).map {
            Self.trimmed(authoredSource[$0.range.upperBound...])
        }
        func applyPrecision(_ target: Words.PrecisionTarget, phrase: Substring, clause: Range<String.Index>) {
            wordSpans.append(span(phrase, .formWord))
            if !roundedOperation, let operand = roundOperand, unitTargets == 0, written.isEmpty {
                switch target {
                case .valid(.nearest(let step)):
                    s = "sangiRoundNearest((\(operand)),(\(step)))"
                    roundedOperation = true
                    return
                case .valid(.places(let count)) where Words.spelling(phrase) != "rounded":
                    s = "round(\(operand),\(count))"
                    roundedOperation = true
                    return
                default: break
                }
            }
            record(.decimal, name: Words.spelling(phrase), clause: clause)
            switch target {
            case .valid(let parameter):
                precision = parameter
                form = .decimal
            case .invalid(let message):
                diagnostic = .issue(message, in: typed, on: phrase.indicesRange, error: false)
            }
        }
        func apply(_ target: Words.Target, clause: Range<String.Index>) {
            wordSpans.append(span(target.phrase, .formWord))
            wordSpans += target.filler.map { span($0, .filler) }
            baseTitle = target.baseTitle
            codeLanguage = target.key == "python" ? .python : nil
            primeAlias = Words.primeFactorAliases.contains(target.key)
            contextualForm = target.forms.count > 1 ? target.key : nil
            let mixedUnit = target.key == "mixed" &&
                (unitTargets > 0 || sourceMentionsUnits())
            if mixedUnit {
                contextualForm = target.key == "mixed" ? "mixed" : nil
                nativeView = "mixed"
                record(nil, name: target.conflictName, clause: clause)
            } else if let baseTitle {
                baseTarget = baseTitle[...]
                form = .base
                record(baseTitle == "Octal" ? .octal : baseTitle == "Roman" ? .roman : .base,
                       name: target.conflictName, clause: clause)
            } else if let id = target.id {
                record(id, name: target.conflictName, clause: clause)
                form = AnswerForm(idOrLegacyAlias: id.rawValue)
                machineWord = target.machineWord
                if id == .factored { form = primeAlias ? nil : .factors }
                if id == .expanded { expand = true; form = nil }
            } else if let command = Words.Rewrite(spelling: target.key) {
                record(nil, name: command.rawValue, clause: clause)
                rewrite = command
            }
        }
        var claimedCollectVariable = false
        for (i, cut) in cuts.enumerated() {
            if claimedCollectVariable {
                claimedCollectVariable = false
                continue
            }
            let tail = i + 1 < cuts.count ? cuts[i + 1].lowerBound : body.endIndex
            let word = Self.trimmed(typed[cut.upperBound..<tail])
            let before = Self.trimmed(typed[body.startIndex..<cut.lowerBound])
            guard !word.isEmpty else {
                diagnostic = .issue("Choose a unit or form after \(typed[cut].lowercased())", in: typed, on: cut)
                return
            }
            let temperatureTarget = Self.isTemperatureTarget(word, after: before)
            // Unit conversions still require one target. Explicit decompositions
            // follow "as" or "in", like the original mixed-unit phrases.
            let introducesForm = MixedUnits.isFormConnector(typed[cut])
            let unitList = !introducesForm && MixedUnits.isListPrefix(Words.spelling(word))
            let target = Words.target(word, after: typed[cut])
            let legacyUnitPercent = target?.key == "%" && typed[cut].lowercased() == "to" &&
                (unitTargets > 0 || sourceMentionsUnits())
            if !roundedOperation, let operand = roundOperand, unitTargets == 0, written.isEmpty,
               Words.spelling(word) == "even" {
                s = "round(\(operand),0,1)"
                roundedOperation = true
                wordSpans.append(span(word, .formWord))
            } else if let precisionTarget = Words.precision(word, defaultPlaces: math.decimalPlaces) {
                applyPrecision(precisionTarget, phrase: word, clause: before.endIndex..<word.endIndex)
            } else if Words.spelling(word).hasPrefix("group by powers of "),
                      let group = word.wholeMatch(of: /group\s+by\s+powers\s+of\s+([A-Za-z])/.ignoresCase()) {
                collectVariable = String(group.1)
                wordSpans.append(span(word, .formWord))
                record(.collected, clause: before.endIndex..<word.endIndex)
                form = .collected
            } else if introducesForm, let units = MixedUnits(phrase: target?.key ?? Words.spelling(word)) {
                mixedUnits = units
                form = .mixedUnits
                record(.mixedUnits, name: units.phrase, clause: before.endIndex..<word.endIndex)
                wordSpans.append(span(target?.phrase ?? word, .formWord))
                wordSpans += (target?.filler ?? []).map { span($0, .filler) }
            } else if let target, !target.nativeUnit, !legacyUnitPercent {
                if target.id == .collected, i + 1 < cuts.count, typed[cuts[i + 1]].lowercased() == "in" {
                    let end = i + 2 < cuts.count ? cuts[i + 2].lowerBound : body.endIndex
                    let variable = Self.trimmed(typed[cuts[i + 1].upperBound..<end])
                    if variable.wholeMatch(of: /[A-Za-z]/) != nil {
                        guard !Self.constants.contains(variable.lowercased()) else {
                            diagnostic = .issue("Use a polynomial variable", in: typed, on: variable.indicesRange)
                            return
                        }
                        collectVariable = String(variable)
                        claimedCollectVariable = true
                        apply(target, clause: before.endIndex..<variable.endIndex)
                        wordSpans.append(span(typed[cuts[i + 1]], .formWord))
                        continue
                    }
                }
                apply(target, clause: before.endIndex..<word.endIndex)
            } else if Words.spelling(word) == "base" ||
                      !unitList && !temperatureTarget && Words.isPartialForm(word) && !Self.constants.contains(word.lowercased()) &&
                      !isFunction(String(word)) && valueKind(String(word)) == 0 {
                if allowPartialTargets, i == cuts.count - 1, participle == nil {
                    draftTarget = true
                    wordSpans = []
                } else {
                    let message = Words.spelling(word) == "base" ? "Base needs a whole number from 2 to 36" : "Unknown form or unit `\(word)`"
                    diagnostic = .issue(message, in: typed, on: word.indicesRange)
                    return
                }
            } else if let correction = Words.correction(for: word),
                      !Self.constants.contains(word.lowercased()), !isFunction(String(word)), valueKind(String(word)) == 0 {
                diagnostic = .issue("Unknown form or unit `\(word)`. Did you mean `\(correction)`?", in: typed,
                                    on: word.indicesRange, replacing: word.indicesRange, with: correction,
                                    label: "Change to \(correction)", example: "")
                return
            } else {
                if !written.isEmpty { unitAfterForm = unitAfterForm ?? word }
                unitTargets += 1
                if let target { wordSpans += target.filler.map { span($0, .filler) } }
                s += " to " + String(target?.phrase ?? word)
            }
        }
        if let participle, let precisionTarget = Words.precision(participle, defaultPlaces: math.decimalPlaces) {
            applyPrecision(precisionTarget, phrase: participle, clause: body.endIndex..<participle.endIndex)
        } else if let participle, let target = Words.target(participle) {
            apply(target, clause: body.endIndex..<participle.endIndex)
        } else if cuts.isEmpty, !finalWord.isEmpty, body.wholeMatch(of: Words.primalityQuestion) == nil,
                  let suffix = body.suffix(64).firstMatch(of: /[\p{L}\p{Nd})\]](\s+)([\p{L}]+(?:\s+[\p{L}]+)*)$/),
                  let target = Words.target(suffix.2), !target.nativeUnit, Self.isTopLevelEnd(body),
                  valueKind(String(suffix.2)) == 0, !variables.contains(String(suffix.2)) {
            if body.utf16.count > 20 || typed != input {
                diagnostic = .issue("Put `\(suffix.2)` after as, in or to", in: typed, on: suffix.2.indicesRange,
                                    replacing: suffix.1.indicesRange, with: " in ", label: "Insert in", example: "")
            } else {
                let replacement = String(body[..<suffix.1.startIndex]) + " in " + suffix.2
                diagnostic = .issue("Put `\(suffix.2)` after as, in or to", in: typed, on: suffix.2.indicesRange,
                                    replacing: body.indicesRange, with: replacement)
            }
            return
        }
        if Self.isIncompleteNumber(s) { unfinished = true; return }
        if hasAns, Self.usesLeadingOperator(typed) { s = "ans " + s }
        let arguments = Self.spacedArguments(s, isFunction: isFunction)
        let acceptsSpacedArguments = arguments.map { args in
            guard Words.leadingVerb(in: s) == nil, let max = arity(String(args.name)) else { return false }
            return max < 0 || args.values.count <= max
        } ?? false
        let boundedIntegral = s.firstMatch(of: /^(?:∫|(?:int|integral|integrate)\s).*\.\./.ignoresCase()) != nil
        let normalized = !acceptsSpacedArguments && !boundedIntegral ? Self.numbers(s) : (s, nil)
        if let issue = normalized.1 {
            diagnostic = s == typed ? issue : Self.numbers(typed).1 ?? issue
            return
        }
        s = normalized.0
        if let call = s.wholeMatch(of: /([\p{L}_][\p{L}\p{Nd}_]*)\s+(\[.+\])/.ignoresCase()),
           isFunction(String(call.1)) {
            s = "\(call.1)(\(call.2))"
        }
        let clauses = Self.split(s[...], on: ",")
        let congruences = clauses.compactMap { clause -> (Substring, String)? in
            guard let m = clause.wholeMatch(of: /([\p{L}_][\p{L}\p{Nd}_]*)\s*≡\s*(.+?)(?:\s*\(\s*(?:mod\s+)?(.+?)\s*\)|\s+mod\s+(.+))/.ignoresCase()) else { return nil }
            return (m.1, "\(m.2), \(m.3 ?? m.4 ?? "")")
        }
        if let first = congruences.first, congruences.count == clauses.count,
           congruences.allSatisfy({ $0.0 == first.0 }) {
            let rows = congruences.map(\.1).joined(separator: "; ")
            s = congruences.count == 1 ? "crt([[\(rows)]])" : "crt([\(rows)])"
        }
        if s.range(of: "constant", options: .caseInsensitive) != nil {
            let conversion = s.range(of: " to ")
            let name = s[..<(conversion?.lowerBound ?? s.endIndex)]
            if let constant = MeasuredConstants.constant(named: name) {
                measuredConstant = constant
                let target = conversion.map { String(s[$0.lowerBound...]) } ?? constant.unit.map { " to " + $0 } ?? ""
                s = constant.nominal + target
            }
        }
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
           let target = Self.legacyLeadingForm(m.1) {
            s = String(m.2)
            form = form ?? target
            if written.isEmpty { record(target.id) }
        }
        // "hex 255", "binary 10": a form named before a plain number. hex(ff) still reads ff as hexadecimal.
        if let m = s.wholeMatch(of: /([A-Za-z]+)\s+((?:\d(?:[eE](?=[+\-−]?\d))?|[.\s+\-−*×·⋅\/÷^()!])+)/),
           m.2.contains(where: \.isNumber), let target = Self.legacyLeadingForm(m.1) {
            s = String(m.2)
            form = form ?? target
            if written.isEmpty { record(target.id) }
        }

        var explicitSolve = false
        var rootCommand = false
        var rootTarget: String?
        if let suffix = s.firstMatch(of: Words.equationField) {
            complex = ["ℂ", "c", "complex"].contains(suffix.1.lowercased())
            factorField = complex || ["ℝ", "r", "reals"].contains(suffix.1.lowercased())
            nonRealField = !factorField || complex
            s.removeSubrange(suffix.range)
        }
        if let subject = Words.subjectPrefix(in: s[...]) {
            s = "solve " + s[subject.range.upperBound...] + " for " + subject.1
        }
        if let terms = s.firstMatch(of: Words.solveTerms), !Relations(s).equalities.isEmpty {
            s.removeSubrange(terms.range)
        }
        let plotSource = s.wholeMatch(of: /plot\s*\((.*)\)/.ignoresCase())?.1
            ?? s.prefixMatch(of: /plot\s+/.ignoresCase()).map { s[$0.range.upperBound...] }
        if let plotSource {
            let curves = Self.split(plotSource, on: ",")
            if curves.contains(where: \.isEmpty) { unfinished = true; return }
            if curves.count > 6 {
                diagnostic = .issue("Plot up to six functions", in: typed)
                return
            }
            plotLabels = curves.map(String.init)
            s = curves.map { curve in
                let variable = Self.plotVariable(in: curve)
                return curve.replacing(Self.token) { $0.0 == variable ? "x" : String($0.0) }
            }.joined(separator: "\u{1E}") // CQalc parses each curve separately.
        }
        // Verbs at the front, each with every spelling.
        if let command = s.wholeMatch(of: Words.divisorPhrase) {
            s = String(command.2)
            if Words.spelling(command.1) != "factors" {
                primeAlias = true
                viewVerb = .factored
                verbRange = authoredSource.wholeMatch(of: Words.divisorPhrase).map { authoredSource.startIndex..<$0.2.startIndex }
            } else {
                s = "divisors(\(s))"
                infoNote = command.2.utf8.count <= 36 ? "Prime factors: \(command.2) factored" : "Use n factored for prime factors"
            }
        } else if let command = s.wholeMatch(of: Words.primeBoundPhrase) {
            s = "\(command.1.lowercased() == "after" ? "nextprime" : "prevprime")(\(command.2))"
        } else if let command = s.wholeMatch(of: Words.primalityQuestion) {
            s = "isprime(\(command.1))"
        } else if let command = s.wholeMatch(of: Words.squareQuestion) {
            s = "issquare(\(command.1))"
        } else if let command = s.wholeMatch(of: Words.integerRootPhrase) {
            s = "isqrt(\(command.1))"
        } else if let command = s.wholeMatch(of: Words.nthPrimePhrase) {
            s = "nthprime(\(command.1))"
        } else if let phrase = s.wholeMatch(of: /collect\s+(.+)\s+by\s+([A-Za-z])/.ignoresCase()) {
            s = "collect(\(phrase.1), \(phrase.2))"
        } else if s.prefixMatch(of: /^solve\s*\(\s*\[/.ignoresCase()) == nil,
                  let command = Words.leadingVerb(in: s), let rest = Self.verb(after: command.endIndex, in: s) {
            let name = Words.spelling(command)
            s = rest
            if s.prefixMatch(of: /of\s+/.ignoresCase()) != nil { s = String(s.dropFirst(2).drop(while: \.isWhitespace)) }
            let commandLength = command.utf16.count
            if commandLength <= authoredSource.utf16.count {
                let range = NSRange(location: authoredSource.startIndex.utf16Offset(in: typed), length: commandLength)
                if let authored = Range(range, in: typed) {
                    let tail = typed[authored.upperBound...].drop(while: \.isWhitespace)
                    let filler = name == "complete the square" ? /(?:of|on)\s+/.ignoresCase() : /of\s+/.ignoresCase()
                    let operand = tail.prefixMatch(of: filler)?.range.upperBound ?? tail.startIndex
                    verbRange = authored.lowerBound..<operand
                    if name == "complete the square" || name == "long division" {
                        wordSpans.append(span(typed[authored], .formWord))
                        if operand != tail.startIndex {
                            wordSpans.append(span(Self.trimmed(typed[tail.startIndex..<operand]), .filler))
                        }
                    }
                }
            }
            if name.hasPrefix("factor") { factor = true; viewVerb = .factored }
            else if name == "expand" { expand = true; viewVerb = .expanded }
            else if let id = Words.formID(name), id.isNamedRewrite {
                form = form ?? AnswerForm(idOrLegacyAlias: id.rawValue)
                viewVerb = id
            }
            else if name == "complete the square" {
                if let on = s.prefixMatch(of: /on\s+/.ignoresCase()) {
                    s = String(s[on.range.upperBound...])
                }
                form = form ?? .vertex
                viewVerb = .vertex
            }
            else if name == "long division" { form = form ?? .division; viewVerb = .longDivision }
            else if name == "solve" || name == "rearrange" { explicitSolve = true }
            else if let command = Words.Rewrite(spelling: name) { rewrite = command }
            else if ["together", "cancel", "apart", "zeros", "roots"].contains(name) || name.hasPrefix("partial") {
                rootCommand = ["zeros", "roots"].contains(name)
                algebraVerb = rootCommand ? "zeros" : name.hasPrefix("partial") ? "apart" : name
                if rootCommand {
                    rootTarget = Self.solveCandidate(in: s, variables: variables, contextual: true,
                                                     isFunction: isFunction, valueKind: valueKind)
                }
                if name == "together" || name == "cancel" {
                    form = form ?? (expand ? .expanded : .combined)
                    viewVerb = .combined
                }
                if name == "apart" || name.hasPrefix("partial") {
                    form = form ?? (expand ? .expanded : .partialFractions)
                    viewVerb = .partialFractions
                }
            }
        } else if let derivative = s.wholeMatch(of: Self.derivative), let operand = derivative.4 {
            let variable = derivative.2 ?? derivative.3 ?? "x"
            let order = derivative.1?.compactMap { "⁰¹²³⁴⁵⁶⁷⁸⁹".firstIndex(of: $0)?.utf16Offset(in: "⁰¹²³⁴⁵⁶⁷⁸⁹") }
                .map(String.init).joined() ?? ""
            s = "diff(\(operand), \(variable), \(order.isEmpty ? "1" : order)\(derivative.5.map { ", " + $0 } ?? ""))"
        } else if let phrase = s.wholeMatch(of: Self.derivativePhrase),
                  phrase.2 != nil || !phrase.1.hasPrefix("(") ||
                    s.prefixMatch(of: /derivative\s+of\s+/.ignoresCase()) != nil {
            let free = Self.freeCalculusSymbols(in: String(phrase.1), isFunction: isFunction, valueKind: valueKind)
            let binder = phrase.2.map(String.init) ?? (free.count == 1 ? free.first : nil) ?? "x"
            s = "diff(\(phrase.1), \(binder))"
        } else if let bounds = s.wholeMatch(of: Self.integralBounds) {
            let (integrand, variable) = Self.differential(bounds.3)
            let declared = variable.isEmpty ? "" : ", " + variable
            s = "integrate(\(integrand), \(bounds.1), \(bounds.2)\(declared))"
            s = Self.calculusSyntax(s[...], in: s, variables: variables, isFunction: isFunction, valueKind: valueKind).source
        } else if let integral = s.wholeMatch(of: Self.antiderivative) {
            s = "integrate(\(integral.1), \(integral.2))"
        } else if let rest = s.hasPrefix("∫") ? s.dropFirst().trimmingCharacters(in: .whitespaces)
            : Self.verb(/integrate|integral/, in: s) ?? Self.verb(/int/, in: s, parens: false) {
            if s.prefixMatch(of: /int\s/.ignoresCase()) != nil,
               Self.names(in: rest).isDisjoint(with: ["x", "y", "z"]) {
                s = "int(\(rest))"
            } else {
                let operand = rest.prefixMatch(of: /of\s+/.ignoresCase()).map { rest[$0.range.upperBound...] } ?? rest[...]
                s = "integrate(\(operand))"
                s = Self.calculusSyntax(s[...], in: s, variables: variables, isFunction: isFunction, valueKind: valueKind).source
            }
        }
        if let viewVerb {
            written.insert((viewVerb, Words.byID[viewVerb]!.canonical, verbRange), at: 0)
        } else if let verbRange, let rewrite {
            written.insert((nil, rewrite.rawValue, verbRange), at: 0)
        }
        writtenForm = written.first?.id
        if let externalForm {
            let authored = written.first
            if !(externalForm == .mixedUnits && authored?.id == .mixedUnits),
               !(externalForm == .base && authored?.id == .base),
               !(externalForm == .binaryWidth && authored?.id == .binaryWidth),
               authored?.id != externalForm || authored?.name != Words.byID[externalForm]!.canonical {
                record(externalForm)
            }
        }
        let radixAliases = ["base 2": "binary", "base 8": "octal", "base 16": "hex"]
        var seen: Set<String> = []
        let names = written.map(\.name).filter { seen.insert(radixAliases[$0] ?? $0).inserted }
        if names.count == 1, externalForm == nil { writtenForm = written.last?.id }
        if names.count <= 1, let unitAfterForm {
            diagnostic = .issue("Put unit conversions before the form", in: typed, on: unitAfterForm.indicesRange)
            return
        }
        if names.count > 1 {
            formConflict = true
            form = nil
            baseTitle = nil
            machineWord = nil
            mixedUnits = nil
            codeLanguage = nil
            factor = false
            expand = false
            rewrite = nil
            contextualForm = nil
            collectVariable = nil
            precision = nil
            primeAlias = false
            let lastChoice = written.last
            let discarded = lastChoice?.range == nil ? [] : written.dropLast().compactMap(\.range)
            let forms = names.joined(separator: " or ")
            if let lastChoice, let first = discarded.min(by: { $0.lowerBound < $1.lowerBound }),
               let last = discarded.max(by: { $0.upperBound < $1.upperBound }) {
                let edit = first.lowerBound..<last.upperBound
                var replacement = ""
                var position = edit.lowerBound
                for range in discarded.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                    replacement += typed[position..<range.lowerBound]
                    position = range.upperBound
                }
                diagnostic = .issue("Pick one: \(forms)", in: typed, replacing: edit, with: replacement,
                                    label: "Keep \(lastChoice.name)", example: "", error: false)
            } else {
                diagnostic = .issue("Pick one: \(forms)", in: typed, error: false)
            }
        }
        if let algebraVerb, viewVerb == nil || !formConflict { s = algebraVerb + "(" + s + ")" }
        if let nativeView, !formConflict { s += " to " + nativeView }
        factor = form == .factors || (factor && form == nil && !expand)
        let domain: SolveDomain = complex ? .complex : .real
        if let phrase = (explicitSolve ? "solve " + s : s).wholeMatch(of: Words.bracketedSolve) {
            let bounds = Self.split(phrase.2, on: ",")
            guard bounds.count == 2, bounds.allSatisfy({ !$0.isEmpty }) else {
                diagnostic = .issue("Use solve … on [lower, upper]", in: typed)
                return
            }
            var equation = String(phrase.1)
            let target = Relations(equation).target
            if let target { equation.removeSubrange(target.range) }
            let name = phrase.3.map(String.init) ?? target?.name ?? Self.solveCandidate(in: equation, variables: variables, contextual: true,
                                                           isFunction: isFunction, valueKind: valueKind) ?? "x"
            s = "nsolve(\(equation), \(name), \(bounds[0]), \(bounds[1]))"
        } else if explicitSolve, Relations(s, bracket: true).bracketDraft {
            if s.contains("]") { diagnostic = .issue("Use solve … on [lower, upper]", in: typed) }
            else { unfinished = true }
            return
        }
        if let call = s.wholeMatch(of: /nsolve\s*\((.*)\)/.ignoresCase()) {
            let args = Self.split(call.1, on: ",")
            guard !factorField, args.count == 4, args.allSatisfy({ !$0.isEmpty }),
                  let target = Self.bareSymbol(args[1]), !Self.constants.contains(target.lowercased()) else {
                diagnostic = .issue("Use nsolve(equation, variable, lower, upper) over the reals", in: typed)
                return
            }
            let operand = Self.ungroup(args[0])
            let relations = Relations(String(operand))
            guard !relations.compares, relations.equalities.count <= 1 else {
                diagnostic = .issue("nsolve needs an equation or an expression", in: typed)
                return
            }
            let equation = relations.equalities.isEmpty ? "(\(operand))=0" : String(operand)
            intent = .solve(target: target, domain: .real)
            s = "nsolve(\(equation), \(args[1]), \(args[2]), \(args[3]))"
        } else if let system = Self.affineSystem(in: s) {
            if system.variables == nil, system.equations.last.map(Self.isSystemDraft) == true {
                unfinished = true
                return
            }
            let localNames = system.variables?.compactMap(Self.bareSymbol)
                ?? Self.orderedFreeSymbols(in: system.equations.joined(separator: ","), variables: variables,
                                          isFunction: isFunction, valueKind: valueKind)
            guard !system.equations.isEmpty,
                  system.equations.allSatisfy({ Self.isSystemEquation($0) }),
                  !localNames.isEmpty, localNames.count == Set(localNames).count,
                  system.variables.map({ $0.count == localNames.count }) ?? true else {
                diagnostic = .issue("Use solve([equations], [distinct variables])", in: typed)
                return
            }
            guard system.equations.count <= 32, localNames.count <= 32 else {
                diagnostic = .issue("Matrix size limit is 32×32", in: typed)
                return
            }
            intent = .solve(target: nil, domain: domain)
            let equations = system.equations.map { "(\($0))" }.joined(separator: ",")
            // Quoted declarations preserve the order and spelling independently of the calculator's units.
            let declarations = localNames.map { "\"\($0)\"" }.joined(separator: ",")
            s = "sangiAffine([\(equations)],[\(declarations)],\(domain == .complex ? 1 : 0))"
        } else if s.prefixMatch(of: /^linsolve\s*\(/.ignoresCase()) != nil {
            intent = .solve(target: nil, domain: domain)
        } else if let call = s.wholeMatch(of: /solve\s*(\(.*\))/.ignoresCase()),
           Self.closing(call.1) == s.index(before: s.endIndex) {
            let arguments = Self.split(call.1.dropFirst().dropLast(), on: ",")
            if let body = arguments.first, Relations(String(body)).equalities.count > 1 {
                diagnostic = .issue("Use == to compare", in: typed)
                return
            }
            let target = arguments.dropFirst().first.flatMap(Self.bareSymbol) ??
                arguments.first.flatMap {
                    Self.solveCandidate(in: String($0), variables: variables, contextual: true,
                                        isFunction: isFunction, valueKind: valueKind)
                } ?? "x"
            intent = .solve(target: target, domain: domain)
            if arguments.count <= 2, let equation = arguments.first {
                let ungrouped = Self.ungroup(equation)
                let relationships = Relations(String(ungrouped))
                let body = if relationships.compares { String(ungrouped) }
                    else if relationships.equalities.isEmpty { "(\(equation))=0" }
                    else { String(equation) }
                s = "solve(\(body), \(arguments.dropFirst().first.map(String.init) ?? target))"
            }
        } else if rootCommand {
            intent = .solve(target: rootTarget, domain: domain)
        } else if comparisonQuestion {
            intent = .compare
        } else if explicitSolve || !authoredRelations.equalities.isEmpty || authoredRelations.compares || authoredRelations.target != nil {
            let suffix = Relations(s).target
            if let suffix { s.removeSubrange(suffix.range) }
            let relations = Relations(s)
            if let equation = relations.equalities.first, explicitSolve || suffix != nil || !relations.compares {
                let lhs = Self.trimmed(s[..<equation.lowerBound])
                let operand = String(lhs)
                let bare = Self.bareSymbol(lhs)
                let name = suffix?.name ?? (bare.flatMap { Self.constants.contains($0) ? nil : $0 })
                    ?? Self.solveCandidate(in: s, variables: variables, contextual: explicitSolve,
                                           isFunction: isFunction, valueKind: valueKind)
                if let name = name ?? (explicitSolve ? "x" : nil) {
                    intent = .solve(target: name, domain: domain)
                    let left: String
                    if let mod = InputDiagnostic.modulus(in: operand) {
                        left = "mod(\(Self.trimmed(operand[..<mod.keyword.lowerBound])), \(Self.trimmed(operand[mod.operand])))"
                    } else { left = operand }
                    s = "solve(\(left)\(s[equation.lowerBound...]), \(name))"
                } else { intent = .compare }
            } else if explicitSolve || suffix != nil {
                let ungrouped = String(Self.ungroup(s[...]))
                let compares = Relations(ungrouped).compares
                let target = suffix?.name ?? (compares ? Self.solveCandidate(in: ungrouped, variables: variables, contextual: true,
                    isFunction: isFunction, valueKind: valueKind) : nil) ?? "x"
                intent = .solve(target: target, domain: domain)
                s = compares ? "solve(\(ungrouped), \(target))" : "solve((\(s))=0, \(target))"
            } else if relations.compares { intent = .compare }
        }
        if let issue = InputDiagnostic.emptySlot(in: s) {
            s = issue.expression
            if diagnostic == nil, let original = InputDiagnostic.emptySlot(in: typed) { diagnostic = original.issue }
        }
        if let args = Self.spacedArguments(s, isFunction: isFunction) {
            s = "\(args.name)(\(args.values.joined(separator: ", ")))"
            if let issue = Radix.diagnostic(in: s) {
                diagnostic = .issue(issue.message ?? "Invalid radix digits", in: typed)
                return
            }
        }
        if let mod = InputDiagnostic.modulus(in: s) {
            let operand = s[mod.operand].trimmingCharacters(in: .whitespaces)
            missingModulus = operand.isEmpty
            // Keep the existing left-associative reading of an explicit chain.
            if !operand.isEmpty, InputDiagnostic.modulus(in: operand) == nil {
                let left = Self.trimmed(s[..<mod.keyword.lowerBound])
                if let inverse = left.wholeMatch(of: /inv\s*\((.+)\)/.ignoresCase()),
                   Self.split(inverse.1, on: ",").count == 1 {
                    s = "modinv(\(inverse.1), \(operand))"
                } else {
                    // Keep the power inside mod so the engine can use modular arithmetic before exponentiating.
                    s = "mod(\(left), \(operand))"
                }
            }
        }
        if baseTitle != nil, let baseTarget { s += " to " + baseTarget.lowercased() }
        s = Self.matrixPhrases(s, isMatrix: matrixBindings.contains)
        let source = Self.rewriteNativeGroups(Self.rewriteCalls(s)).replacing(Self.token) {
            if ["inf", "infinity"].contains($0.0.lowercased()), !variables.contains(String($0.0)) { return "∞" }
            if let start = $0.0.prefixMatch(of: /0[bBoO](?=\.)/) {
                return String(start.0) + "0" + $0.0[start.range.upperBound...]
            }
            return String($0.0)
        }
        var usesCommonLog = false
        expression = source.replacing(Self.token) { match in
            guard match.0.lowercased() == "log" else { return String(match.0) }
            let tail = source[match.range.upperBound...].drop(while: \.isWhitespace)
            guard Self.isCommonLog(tail) else { return String(match.0) }
            usesCommonLog = true
            return "log10"
        }
        if usesCommonLog { logReading = "log₁₀" }
        if !math.implicitMultiplication,
           let issue = InputDiagnostic.implicitMultiplication(in: expression, typed: typed, variables: variables,
                                                              isFunction: isFunction, valueKind: valueKind) {
            diagnostic = issue
            return
        }
        let operators = expression.matches(of: Self.token)
        if (acceptsSpacedArguments || boundedIntegral), let issue = Self.repetendIssue(in: expression, tokens: operators) {
            diagnostic = .issue(issue.message ?? "Invalid repeating decimal", in: typed)
            return
        }
        scalarNotation = Self.scalarNotation(in: operators, isFunction: isFunction, caretIsXOR: math.caretIsXOR)
        validateXOR = operators.contains {
            $0.0 == "⊕" || $0.0.lowercased() == "xor" || math.caretIsXOR && $0.0 == "^"
        }
        if validateXOR {
            let cells = Self.matrixSpaces(in: expression)
            expression = expression.replacing(Self.token) {
                if cells.contains($0.range.lowerBound) { return "," }
                if $0.0 == "⊕" || $0.0.lowercased() == "xor" || math.caretIsXOR && $0.0 == "^" { return " xor " }
                return String($0.0)
            }
        }
        authoredAngles = Self.angleTokens(validateXOR ? expression.matches(of: Self.token) : operators)
        let contextualLine = unitTargets == 0 && !expression.isEmpty && !formConflict &&
            (collectVariable != nil || [form?.id, externalForm].compactMap { $0 }.contains { $0.isAlgebra || $0.isNamedRewrite } ||
             rewrite != nil || expand || factor)
        scopes = Self.scopeRegions(in: expression, plot: !plotLabels.isEmpty, rootTarget: rootTarget,
                                   contextualLine: contextualLine)
        if contextualLine, let collectVariable {
            scopes.append(ScopeRegion(range: expression.startIndex..<expression.endIndex, binder: collectVariable,
                                      kind: .freeParameter))
        }
        if typed.utf16.count <= Self.previewLimit {
            var displayScopes = Self.scopeRegions(in: typed, authored: true)
            if let binder = authoredSource.wholeMatch(of: Self.derivativePhrase)?.2 {
                wordSpans.append(span(binder, .symbol))
            }
            if contextualLine || explicitSolve || (solving && authoredSource.prefixMatch(of: /(?:solve|nsolve|linsolve)\s*\(/.ignoresCase()) == nil)
                || Words.subjectPrefix(in: authoredSource) != nil || authoredRelations.target != nil
                || authoredSource.wholeMatch(of: Self.derivative) != nil
                || authoredSource.wholeMatch(of: Self.antiderivative) != nil
                || authoredSource.wholeMatch(of: Self.integralBounds) != nil
                || authoredSource.prefixMatch(of: /(?:differentiate|derivative of|collect|integrate|integral)\s+/.ignoresCase()) != nil {
                displayScopes.append(ScopeRegion(range: authoredSource.indicesRange, binder: nil, kind: .freeParameter))
            }
            if !plotLabels.isEmpty, let command = authoredSource.prefixMatch(of: /plot\s*/.ignoresCase()) {
                var curves = Self.trimmed(authoredSource[command.range.upperBound...])
                if curves.first == "(" { curves = Self.ungroup(curves) }
                for curve in Self.split(curves, on: ",") where !curve.isEmpty {
                    displayScopes.append(ScopeRegion(range: curve.indicesRange, binder: Self.plotVariable(in: curve),
                                                     kind: .calculusVariable))
                }
            }
            if !displayScopes.isEmpty || unitTargets == 0 {
                var scope = ScopeRegion.Cursor(displayScopes)
                var units = UnitContext(cellSeparators: Self.matrixSpaces(in: typed))
                let tokens = authoredSource.matches(of: Self.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
                let displayUnits = Self.displayUnitSymbols
                for (index, token) in tokens.enumerated() {
                    scope.advance(to: token.range.lowerBound)
                    let name = String(token.0)
                    let contextual = scope.contextual > 0
                    let unit = units.consume(tokens, at: index, contextual: contextual, valueKind: valueKind,
                                             hasBinding: variables.contains)
                    let binder = scope.binders[name]?.isEmpty == false
                    let bareLetter = unitTargets == 0 && name.count == 1 && name.first?.isLetter == true
                    if contextual || binder || bareLetter,
                       displayUnits.contains(name) || binder && Self.constants.contains(name.lowercased()),
                       binder || !Self.constants.contains(name.lowercased()),
                       binder || !Self.functionApplication(tokens, at: index, contextual: true, isFunction: isFunction) {
                        wordSpans.append(span(token.0, unit ? .authoredUnit : .symbol))
                    }
                }
            }
        }
    }

    static func isCommonLog(_ tail: Substring) -> Bool {
        guard let next = tail.first, !"₀₁₂₃₄₅₆₇₈₉".contains(next) else { return false }
        return next != "(" || singleArgument(tail, separators: ",;") != nil
    }

    private static func scalarNotation(in tokens: [Regex<Substring>.Match], isFunction: (String) -> Bool,
                                       caretIsXOR: Bool) -> ScalarNotation {
        var notation = ScalarNotation.none
        var depth = 0
        var ignoredDepth: Int?
        var startsArguments = false
        var exponent = false
        var exponentOperand = false
        for token in tokens {
            let word = token.0
            if word.first?.isWhitespace == true { continue }
            let power = word == "**" || word == "^" && !caretIsXOR
            if word == "(" || word == "[" {
                depth += 1
                if ignoredDepth == nil, word == "[" || startsArguments || exponent && !exponentOperand {
                    ignoredDepth = depth
                    exponentOperand = exponent
                }
                startsArguments = false
                continue
            }
            if word == ")" || word == "]" {
                if ignoredDepth == depth { ignoredDepth = nil }
                depth -= 1
                continue
            }
            if ignoredDepth != nil { continue }
            if power {
                exponent = true
                exponentOperand = false
                continue
            }
            if exponent {
                if !exponentOperand {
                    if ["+", "-", "−", "√", "∛", "∜"].contains(word) { continue }
                    exponentOperand = true
                    startsArguments = word.first?.isLetter == true && isFunction(String(word))
                    continue
                }
                if word == "!" { continue }
                exponent = false
            }
            if ["/", "∕", "÷", "√", "∛", "∜", "π", "pi", "e", "sqrt", "cbrt", "root"].contains(word.lowercased()) {
                return .exact
            }
            startsArguments = word.first?.isLetter == true && isFunction(String(word))
            if word.first?.isNumber == true || word.first == "." {
                if word.prefixMatch(of: /0[xXbBoO]/) != nil {
                    if notation == .none, word.contains(".") { notation = .decimal }
                    continue
                }
                if word.firstMatch(of: /[eE][+−-]?[0-9]+$/) != nil { notation = .scientific }
                else if notation == .none, word.count > 1, word.contains(".") { notation = .decimal }
            }
        }
        return notation
    }

    private static func angleTokens(_ tokens: [Regex<Substring>.Match]) -> [Range<String.Index>: String] {
        let spellings = ["deg": "deg", "degree": "deg", "degrees": "deg", "°": "deg",
                         "rad": "rad", "radian": "rad", "radians": "rad",
                         "turn": "turn", "turns": "turn", "rev": "turn", "gon": "gon", "grad": "gon"]
        let products: Set<Substring> = ["*", "·", "⋅", "×", "/", "∕"]
        var result: [Range<String.Index>: String] = [:]
        var previous: Regex<Substring>.Match?
        for (i, token) in tokens.enumerated() where !token.0.allSatisfy(\.isWhitespace) {
            defer { previous = token }
            guard let unit = spellings[token.0.lowercased()] else { continue }
            if token.0 == "°", i + 1 < tokens.count, ["C", "F"].contains(tokens[i + 1].0) { continue }
            let afterOperand = previous.map {
                products.contains($0.0) || [")", "]"].contains($0.0) || $0.0.first?.isNumber == true
                    || $0.range.upperBound < token.range.lowerBound && bareSymbol($0.0) != nil
            } ?? false
            let beforeProduct = tokens.dropFirst(i + 1).first { !$0.0.allSatisfy(\.isWhitespace) }
                .map { products.contains($0.0) } ?? false
            if token.0 == "°" || afterOperand || beforeProduct {
                result[token.range] = unit
            }
        }
        return result
    }

    static let infixWords: Set<String> = ["mod", "modulo", "rem", "xor", "and", "or", "nand", "nor",
                                          "times", "div", "choose", "perm", "plus", "minus"]

    static let constants: Set<String> = ["π", "pi", "e", "i", "∞", "inf", "infinity", "true", "false"]
    private static let displayUnitSymbols = Set(UnitChoice.choices.map(\.symbol)).union(["C", "F"])
    static let nativeSymbols: Set<String> = ["x", "y", "z"]

    static func bareSymbol(_ word: Substring) -> String? {
        if word.wholeMatch(of: name) != nil { return String(word) }
        guard let first = word.first, first == "'" || first == "\"", word.last == first else { return nil }
        let symbol = word.dropFirst().dropLast()
        return symbol.wholeMatch(of: name) == nil ? nil : String(symbol)
    }

    private static func solveCandidate(in source: String, variables: Set<String>, contextual: Bool,
                                       isFunction: (String) -> Bool, valueKind: (String) -> Int32) -> String? {
        var scopes = ScopeRegion.Cursor(scopeRegions(in: source))
        var unitContext = UnitContext()
        var candidate: String?
        var rank = Int.max
        let tokens = source.matches(of: token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        for (i, match) in tokens.enumerated() {
            let word = String(match.0)
            let index = match.range.lowerBound
            scopes.advance(to: index)
            let inContext = contextual || scopes.contextual > 0
            if unitContext.consume(tokens, at: i, contextual: inContext, valueKind: valueKind) { continue }
            guard let symbol = bareSymbol(match.0), !constants.contains(symbol.lowercased()),
                  !infixWords.contains(symbol.lowercased()), (contextual || !variables.contains(symbol)),
                  scopes.binders[symbol]?.isEmpty != false,
                  !functionApplication(tokens, at: i, contextual: inContext, isFunction: isFunction)
            else { continue }
            guard inContext && (scopes.contextual > 0 || symbol.count == 1)
                || valueKind(symbol) == 0 || word != symbol else { continue }
            let priority = ["x", "y", "z"].firstIndex(of: symbol) ?? 3
            if priority < rank {
                candidate = symbol
                rank = priority
                if rank == 0 { break }
            }
        }
        return candidate
    }

    static func functionApplication(_ tokens: [Regex<Substring>.Match], at i: Int, contextual: Bool,
                                    isFunction: (String) -> Bool) -> Bool {
        guard i + 1 < tokens.count else { return false }
        let token = tokens[i]
        let next = tokens[i + 1]
        let hasOperand = next.0 == "(" || contextual &&
            (token.range.upperBound < next.range.lowerBound &&
                (next.0.first?.isNumber == true || next.0.wholeMatch(of: name) != nil) ||
             token.range.upperBound == next.range.lowerBound && i + 2 < tokens.count &&
                next.0.allSatisfy { "⁰¹²³⁴⁵⁶⁷⁸⁹".contains($0) })
        return hasOperand && isFunction(String(token.0))
    }

    struct UnitContext {
        private var active = false
        let cellSeparators: Set<String.Index>

        init(cellSeparators: Set<String.Index> = []) { self.cellSeparators = cellSeparators }

        mutating func consume(_ tokens: [Regex<Substring>.Match], at i: Int, contextual: Bool,
                              valueKind: (String) -> Int32, hasBinding: (String) -> Bool = { _ in false }) -> Bool {
            let token = tokens[i]
            let word = token.0
            let previous = i > 0 ? tokens[i - 1] : nil
            if let previous, cellSeparators.contains(previous.range.upperBound) { active = false; return false }
            let numberBefore = previous?.0.first?.isNumber == true
            let spaced = previous.map { $0.range.upperBound < token.range.lowerBound } == true
            let unitLink = previous.map { ["/", "∕", "*", "·", "⋅", "×"].contains($0.0) } == true
            let followsUnit = active && spaced && previous.map { valueKind(String($0.0)) == 1 } == true
            if previous?.0 == "°", word == "C" || word == "F" {
                active = true
                return true
            }
            if ((numberBefore && (spaced || !contextual && !hasBinding(String(word)) || contextual && word.count > 1))
                || followsUnit || active && unitLink || unitLink && ["rad", "deg"].contains(word)),
               word.wholeMatch(of: name) != nil, valueKind(String(word)) == 1 {
                active = true
                return true
            }
            if !["/", "∕", "*", "·", "⋅", "×", "^", "-", "−"].contains(word),
               word.first?.isNumber != true { active = false }
            return false
        }
    }

    private static func calculusSyntax(_ source: Substring, in input: String, variables: Set<String>,
                                       isFunction: (String) -> Bool, valueKind: (String) -> Int32)
        -> (source: String, clauses: [Range<String.Index>], issue: InputDiagnostic?, draft: Bool) {
        let phrase = source.prefixMatch(of: /[ΣΠ]\s*/)
            ?? source.prefixMatch(of: /(?:sum|product)\s+of\s+/.ignoresCase())
        guard phrase != nil || source.firstMatch(of: /\b(?:sum|product|integral|integrate|limit|lim|maclaurin)\s*\(/.ignoresCase()) != nil
        else { return (String(source), [], nil, false) }

        struct Frame {
            var call = ""
            var start: String.Index
            var argument: String.Index
            var args: [Substring] = []
        }
        struct Edit {
            let range: Range<String.Index>
            let text: String
        }
        var stack: [Frame] = []
        var edits: [Edit] = []
        var clauses: [Range<String.Index>] = []
        var issue: InputDiagnostic?
        var draft = false
        var calculusDepth = phrase == nil ? 0 : 1
        if let phrase {
            let call = phrase.0.first == "Π" || phrase.0.lowercased().hasPrefix("product") ? "product" : "sum"
            stack.append(Frame(call: call, start: source.startIndex, argument: phrase.range.upperBound))
        }
        let names = ["sum", "product", "integral", "integrate", "limit", "lim", "maclaurin"]

        func render(_ part: Substring, with edits: ArraySlice<Edit>) -> String {
            var text = ""
            var start = part.startIndex
            for edit in edits where edit.range.lowerBound >= start && edit.range.upperBound <= part.endIndex {
                text += part[start..<edit.range.lowerBound]
                text += edit.text
                start = edit.range.upperBound
            }
            text += part[start...]
            return text
        }

        func close(_ frame: Frame, before end: String.Index, through limit: String.Index, open: Bool = false) {
            guard !frame.call.isEmpty else { return }
            calculusDepth -= 1
            let args = frame.args + [trimmed(source[frame.argument..<end])]
            let firstChild = edits.lastIndex(where: { $0.range.lowerBound <= frame.start }).map { $0 + 1 } ?? 0
            func normalized(_ part: Substring) -> String { render(part, with: edits[firstChild...]) }
            func append(_ arguments: [String]) {
                edits.removeSubrange(firstChild...)
                let name = switch frame.call {
                case "lim": "limit"
                case "maclaurin": "taylor"
                default: frame.call
                }
                edits.append(Edit(range: frame.start..<limit, text: "\(name)(\(arguments.joined(separator: ", ")))"))
            }
            func symbols(candidates: Set<String> = []) -> Set<String> {
                freeCalculusSymbols(in: normalized(args[0]), candidates: candidates, variables: variables,
                                    isFunction: isFunction, valueKind: valueKind)
            }
            func binder(_ part: Substring) -> String? {
                guard let name = bareSymbol(part),
                      part.first == "'" || part.first == "\"" || name == "e" || !constants.contains(name.lowercased())
                else { return nil }
                return name
            }
            let finiteRange = frame.call == "sum" || frame.call == "product"
            if frame.call == "maclaurin" {
                if args.count == 3, args.allSatisfy({ !$0.isEmpty }) {
                    append([normalized(args[0]), String(args[1]), "0", normalized(args[2])])
                }
            } else if frame.call == "limit" || frame.call == "lim" {
                guard args.allSatisfy({ !$0.isEmpty }) else { return }
                if args.count == 2 { append(args.map(normalized)); return }
                guard (3...4).contains(args.count) else { return }
                var ordered = args.map(normalized)
                // Keep the native point-first spelling when only the last operand can bind.
                if binder(args[1]) != nil { ordered.swapAt(1, 2) }
                if args.count == 4 {
                    let side = args[3].lowercased()
                    if let direction = Words.limitDirection(side) {
                        ordered[3] = direction
                    } else if !["-1", "−1", "0", "1", "+1"].contains(side) {
                        if open, Words.limitDirections.keys.contains(where: { $0.hasPrefix(side) }) {
                            draft = true
                            return
                        }
                        issue = .issue("Use left or right for the limit direction", in: input, on: args[3].indicesRange)
                        return
                    }
                }
                append(ordered)
            } else if finiteRange, args.count == 2 {
                let clause = split(args[1], on: "=")
                if clause.count == 2, let bounds = rangeBounds(clause[1]),
                   binder(clause[0]) != nil, !args[0].isEmpty {
                    clauses.append(args[1].indicesRange)
                    append([normalized(args[0]), normalized(bounds.0), normalized(bounds.1), String(clause[0])])
                } else if open && clause.count == 2 && clause[1].hasSuffix("..") && binder(clause[0]) != nil {
                    draft = true
                } else if !args[1].isEmpty {
                    issue = .issue("Write \(frame.call)(f, k=a..b)", in: input, on: frame.start..<limit)
                }
            } else if args.count == 4 {
                let second = binder(args[1]), fourth = binder(args[3])
                var newOrder = second != nil && fourth == nil
                if let second, let fourth {
                    let free = symbols(candidates: [second, fourth])
                    let newBinder = free.contains(second), legacyBinder = free.contains(fourth)
                    newOrder = newBinder && !legacyBinder
                    if finiteRange {
                        if newBinder == legacyBinder {
                            if second != fourth || args[1] != args[2] || args[2] != args[3] || !newBinder {
                                issue = .issue("Write \(frame.call)(f, k=a..b)", in: input, on: args[1].startIndex..<args[3].endIndex)
                            }
                        } else if issue == nil {
                            let index = newOrder ? 1 : 3
                            let lower = newOrder ? 2 : 1, upper = newOrder ? 3 : 2
                            let replacement = "\(frame.call)(\(args[0]), \(args[index])=\(args[lower])..\(args[upper]))"
                            issue = .issue("Read as " + replacement, in: input,
                                           replacing: frame.start..<limit, with: replacement,
                                           label: "Use binder clause", error: false)
                        }
                    }
                } else if finiteRange && second == nil && fourth == nil && args.allSatisfy({ !$0.isEmpty }) {
                    issue = .issue("Write \(frame.call)(f, k=a..b)", in: input, on: frame.start..<limit)
                }
                if newOrder { append([normalized(args[0]), normalized(args[2]), normalized(args[3]), String(args[1])]) }
            } else if !finiteRange, args.count == 3, args.allSatisfy({ !$0.isEmpty }) {
                let free = symbols().subtracting(variables)
                if free.count == 1, let name = free.first {
                    append(args.map(normalized) + [nativeSymbols.contains(name) ? name : "\"\(name)\""])
                } else if free.count > 1 {
                    issue = .issue("Choose the variable of integration", in: input, on: frame.start..<limit)
                }
            }
        }

        var previous: Substring = ""
        for match in source.matches(of: token) where !match.0.allSatisfy(\.isWhitespace) {
            switch match.0 {
            case "(", "[", "{":
                let call = previous.lowercased()
                let recognized = match.0 == "(" && names.contains(call)
                if recognized {
                    calculusDepth += 1
                    if calculusDepth > 48 {
                        return (String(source), clauses, .issue("Calculus calls can nest up to 48 levels", in: input), false)
                    }
                }
                stack.append(Frame(call: recognized ? call : "", start: recognized ? previous.startIndex : match.range.lowerBound,
                                   argument: match.range.upperBound))
            case ",", ";":
                if let i = stack.indices.last, !stack[i].call.isEmpty {
                    let start = stack[i].argument
                    stack[i].args.append(trimmed(source[start..<match.range.lowerBound]))
                    stack[i].argument = match.range.upperBound
                }
            case ")", "]", "}":
                if let frame = stack.popLast() { close(frame, before: match.range.lowerBound, through: match.range.upperBound) }
            case "=", ">", "<", "≥", "≤", "≠", "!":
                if phrase != nil, stack.count == 1, let frame = stack.first, frame.args.count == 1 {
                    let clause = source[frame.argument..<match.range.lowerBound]
                    let parts = split(clause, on: "=")
                    if parts.count == 2, rangeBounds(parts[1]) != nil {
                        let boundary = trimmed(clause).endIndex
                        close(stack.removeLast(), before: boundary, through: boundary)
                    }
                }
            default: break
            }
            if issue?.isError == true { return (String(source), clauses, issue, false) }
            previous = match.0
        }
        while let frame = stack.popLast() {
            close(frame, before: source.endIndex, through: source.endIndex, open: true)
            if issue?.isError == true { return (String(source), clauses, issue, false) }
        }
        if let phrase, !draft, edits.first?.range.lowerBound != source.startIndex {
            let call = phrase.0.first == "Π" || phrase.0.lowercased().hasPrefix("product") ? "product" : "sum"
            return (String(source), clauses, .issue("Write \(call)(f, k=a..b)", in: input), false)
        }
        return (render(source, with: edits[...]), clauses, issue, draft)
    }

    private static func rangeBounds(_ source: Substring) -> (Substring, Substring)? {
        var depth = 0
        var split: Range<String.Index>?
        for match in source.matches(of: token) {
            switch match.0 {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case ".." where depth == 0:
                guard split == nil, match.range.lowerBound == source.startIndex ||
                    source[source.index(before: match.range.lowerBound)] != "." else { return nil }
                split = match.range
            default: break
            }
        }
        guard let split else { return nil }
        let lower = trimmed(source[..<split.lowerBound]), upper = trimmed(source[split.upperBound...])
        guard !lower.isEmpty, !upper.isEmpty else { return nil }
        return (lower, upper)
    }

    static func splitContextualProduct(_ name: String, includesBinder: (String) -> Bool) -> Bool {
        name.utf8.count == 2 && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0)
        } && name.map(String.init).contains(where: includesBinder)
    }

    private static func isSystemEquation(_ equation: Substring) -> Bool {
        let relations = Relations(String(equation))
        return relations.equalities.count == 1 && !relations.compares && relations.target == nil
            && split(equation, on: "=").allSatisfy { !$0.isEmpty }
    }

    private static func isSystemDraft(_ last: Substring) -> Bool {
        if last.isEmpty { return true }
        let source = String(last)
        let relations = Relations(source)
        return !relations.compares && relations.equalities.count == 1
            && relations.equalities[0].upperBound == source.endIndex
    }

    static func systemEquations(_ source: Substring) -> [Substring]? {
        guard source.contains(","), source.contains("=") else { return nil }
        let parts = split(source, on: ",")
        // Include a trailing draft when checking for chained comparisons.
        // The line-level reader excludes calculus binder equalities.
        return parts.count > 1 && (parts.last?.isEmpty == true || Relations(String(source)).equalities.count > 1)
            && parts.dropLast().allSatisfy(isSystemEquation)
            && parts.last.map({ isSystemEquation($0) || isSystemDraft($0) }) == true ? parts : nil
    }

    private static func affineSystem(in source: String)
        -> (equations: [Substring], variables: [Substring]?)? {
        if let call = source.prefixMatch(of: /^solve\s*\(/.ignoresCase()),
           let end = closing(source[source.index(before: call.range.upperBound)...]), end == source.indices.last {
            let args = split(source[call.range.upperBound..<end], on: ",")
            guard let equations = args.first, equations.first == "[", equations.last == "]" else { return nil }
            if args.count == 1 { return (split(equations.dropFirst().dropLast(), on: ","), nil) }
            guard args.count == 2, args[1].first == "[", args[1].last == "]" else { return ([], []) }
            return (split(equations.dropFirst().dropLast(), on: ","), split(args[1].dropFirst().dropLast(), on: ","))
        }
        guard let equations = systemEquations(source[...]) else { return nil }
        return (equations, nil)
    }

    private static func orderedFreeSymbols(in source: String, variables: Set<String>,
                                           isFunction: (String) -> Bool, valueKind: (String) -> Int32) -> [String] {
        var scopes = ScopeRegion.Cursor(scopeRegions(in: source))
        var units = UnitContext()
        let tokens = source.matches(of: token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        let symbols = tokens.enumerated().compactMap { i, match -> (name: String, quoted: Bool)? in
            scopes.advance(to: match.range.lowerBound)
            guard !units.consume(tokens, at: i, contextual: true, valueKind: valueKind),
                  let symbol = bareSymbol(match.0), scopes.binders[symbol]?.isEmpty != false,
                  match.0 != symbol || !constants.contains(symbol.lowercased()) && !infixWords.contains(symbol.lowercased()),
                  !variables.contains(symbol),
                  !functionApplication(tokens, at: i, contextual: true, isFunction: isFunction) else { return nil }
            return (symbol, match.0 != symbol)
        }
        let singleLetters = Set(symbols.map(\.name).filter { $0.count == 1 })
        let quoted = Set(symbols.filter(\.quoted).map(\.name))
        var seen: Set<String> = []
        return symbols.flatMap { symbol -> [String] in
            let letters = symbol.name.map(String.init)
            if !quoted.contains(symbol.name), splitContextualProduct(symbol.name, includesBinder: singleLetters.contains),
               letters.allSatisfy({ singleLetters.contains($0) || variables.contains($0) }) {
                return letters.filter { !variables.contains($0) }
            }
            return [symbol.name]
        }.filter { seen.insert($0).inserted }
    }

    static func freeCalculusSymbols(in source: String, candidates: Set<String> = [], variables: Set<String> = [],
                                    isFunction: (String) -> Bool, valueKind: (String) -> Int32 = { _ in 0 }) -> Set<String> {
        var scopes = ScopeRegion.Cursor(scopeRegions(in: source))
        var units = UnitContext()
        let tokens = source.matches(of: token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        var names: Set<String> = []
        for (i, match) in tokens.enumerated() {
            scopes.advance(to: match.range.lowerBound)
            if units.consume(tokens, at: i, contextual: true, valueKind: valueKind) { continue }
            guard let word = bareSymbol(match.0), scopes.binders[word]?.isEmpty != false,
                  match.0 != word || (candidates.contains(word) || !constants.contains(word.lowercased())) &&
                    !infixWords.contains(word.lowercased()),
                  !functionApplication(tokens, at: i, contextual: true, isFunction: isFunction)
            else { continue }
            if match.0 == word, !variables.contains(word), splitContextualProduct(word, includesBinder: candidates.contains) {
                names.formUnion(word.map(String.init).filter { scopes.binders[$0]?.isEmpty != false })
            } else {
                names.insert(word)
            }
        }
        return names
    }

    private static let contextualSignatures: [String: (index: Int, kind: ScopeRegion.Kind)] = [
        "solve": (1, .solveTarget), "nsolve": (1, .solveTarget), "sangiaffine": (1, .solveTarget),
        "domain": (1, .solveTarget),
        "simplify": (-1, .freeParameter), "factor": (-1, .freeParameter),
        "expand": (-1, .freeParameter), "together": (-1, .freeParameter), "cancel": (-1, .freeParameter),
        "apart": (-1, .freeParameter),
        "coeff": (2, .freeParameter), "lcoeff": (1, .freeParameter), "tcoeff": (1, .freeParameter),
        "degree": (1, .freeParameter), "ldegree": (1, .freeParameter),
        "punit": (1, .freeParameter), "primpart": (1, .freeParameter), "content": (1, .freeParameter),
        "coefficients": (1, .freeParameter), "collect": (1, .freeParameter),
        "diff": (1, .calculusVariable), "derivative": (1, .calculusVariable), "differentiate": (1, .calculusVariable),
        "integral": (3, .calculusVariable), "integrate": (3, .calculusVariable),
        "limit": (2, .calculusVariable), "lim": (2, .calculusVariable), "taylor": (1, .calculusVariable), "series": (1, .calculusVariable),
        "sum": (3, .sumIndex), "product": (3, .sumIndex), "genvector": (4, .calculusVariable),
        "zeros": (1, .solveTarget), "roots": (1, .solveTarget), "replace": (1, .freeParameter),
    ]

    // List constructors and matrix/vector operators read their operands
    // as algebra. A single-cell list is rewritten to vector(...) before
    // native binding, so it must have the same scope as the brackets.
    private static let contextualCalls: Set<String> = [
        "vector", "matrix", "det", "determinant", "permanent", "inv", "inverse", "modinv",
        "transpose", "conjtranspose", "adj", "adjoint", "cofactor", "rref", "rank", "rk",
        "nullspace", "null", "kernel", "eig", "eigenvalues", "eigvals", "trace", "linsolve",
        "dot", "cross", "norm", "magnitude", "length", "kron", "kronecker",
        "row", "column", "rows", "columns", "element", "elements", "dimension",
        "mergevectors", "matrix2vector", "vertcat", "horzcat", "reshape", "flip", "circshift",
        "entrywise", "distance", "dist", "hypot", "divrem", "quotient", "remainder", "gcd", "lcm",
        "rationalize", "rationalise", "condense", "denest",
    ]

    private static func readsSymbolicArguments(_ name: String) -> Bool {
        if contextualCalls.contains(name) { return true }
        // A raw radix digit string is lexical data, even when it happens to
        // be a registered unit or a symbol name in the current session.
        guard !["hex", "bin", "oct", "base"].contains(name) else { return false }
        return LibraryEntry.byName[name]?.arguments.isEmpty == false
    }

    /// The calculator's current call signatures. A binder covers the first operand and its own
    /// declaration. Bounds, derivative order and evaluation point stay in the enclosing scope.
    private static func scopeRegions(in source: String, plot: Bool = false, rootTarget: String? = nil,
                                     contextualLine: Bool = false, authored: Bool = false) -> [ScopeRegion] {
        let calls = contextualSignatures
        guard !plot else { return [ScopeRegion(range: source.startIndex..<source.endIndex, binder: "x", kind: .calculusVariable)] }
        var scopes: [ScopeRegion] = []
        if contextualLine && !source.isEmpty {
            scopes.append(ScopeRegion(range: source.startIndex..<source.endIndex, binder: nil, kind: .freeParameter))
        }
        let leading = Self.trimmed(source[...])
        if let prefix = leading.prefixMatch(of: /([\p{L}_][\p{L}\p{Nd}_]*)\s+(?!\()/),
           readsSymbolicArguments(prefix.1.lowercased()) {
            scopes.append(ScopeRegion(range: leading.indicesRange, binder: nil, kind: .freeParameter))
        }
        guard source.contains("[") || source.contains("(") else { return scopes }
        struct Frame {
            let call: String
            var start: String.Index
            let contextualStart: String.Index?
            var arguments: [Range<String.Index>] = []

            mutating func addArgument(ending end: String.Index, in source: String) {
                if !call.isEmpty, arguments.count < 5 {
                    arguments.append(Reading.trimmed(source[start..<end]).indicesRange)
                }
            }
        }
        var stack: [Frame] = []
        func close(_ frame: inout Frame, at end: String.Index) {
            if let start = frame.contextualStart, start < end {
                scopes.append(ScopeRegion(range: start..<end, binder: nil, kind: .freeParameter))
            }
            if let signature = Words.polynomialProducerVariables[frame.call], authored {
                frame.addArgument(ending: end, in: source)
                let index = signature == "λ" ? 1 : 2
                if frame.arguments.indices.contains(index), let binder = bareSymbol(source[frame.arguments[index]]) {
                    scopes.append(ScopeRegion(range: frame.arguments[index], binder: binder, kind: .freeParameter))
                }
                return
            }
            guard let signature = calls[frame.call] else { return }
            frame.addArgument(ending: end, in: source)
            let operand = frame.arguments[0]
            var binderIndex = signature.index
            if ["integrate", "integral"].contains(frame.call), frame.arguments.count == 2 { binderIndex = 1 }
            if authored, ["lim", "limit"].contains(frame.call), frame.arguments.count >= 3,
               bareSymbol(source[frame.arguments[1]]) != nil,
               source[frame.arguments[1]] == "e" || !constants.contains(source[frame.arguments[1]].lowercased()) { binderIndex = 1 }
            if authored, signature.kind == .sumIndex, frame.arguments.count == 4,
               bareSymbol(source[frame.arguments[1]]) != nil,
               source[frame.arguments[1]] == "e" || !constants.contains(source[frame.arguments[1]].lowercased()),
               bareSymbol(source[frame.arguments[3]]) == nil || constants.contains(source[frame.arguments[3]].lowercased()) {
                binderIndex = 1
            }
            let declaration = frame.arguments.indices.contains(binderIndex) ? frame.arguments[binderIndex] : nil
            if frame.call == "sangiaffine", let declaration {
                scopes.append(ScopeRegion(range: operand, binder: nil, kind: .freeParameter))
                for token in source[declaration].matches(of: Self.token) {
                    guard token.0.first == "\"", let name = bareSymbol(token.0) else { continue }
                    scopes.append(ScopeRegion(range: operand, binder: name, kind: .solveTarget,
                                              binding: token.range.lowerBound, quotedBinder: true))
                }
                return
            }
            let binder = declaration.flatMap { bareSymbol(source[$0]) }
                ?? (frame.call == "zeros" ? rootTarget : nil)
                ?? (declaration == nil && signature.kind != .freeParameter ? "x" : nil)
            if !operand.isEmpty { scopes.append(ScopeRegion(range: operand, binder: nil, kind: .freeParameter)) }
            if signature.kind == .sumIndex {
                for (index, range) in frame.arguments.enumerated() where index > 0 && index != binderIndex && !range.isEmpty {
                    scopes.append(ScopeRegion(range: range, binder: nil, kind: .freeParameter))
                }
            }
            if let binder {
                let eliminates = signature.kind == .sumIndex || signature.kind == .solveTarget
                    || ["lim", "limit", "genvector"].contains(frame.call)
                    || ["integrate", "integral"].contains(frame.call) && frame.arguments.count >= 3
                        && !frame.arguments[1].isEmpty && !frame.arguments[2].isEmpty
                    || ["diff", "derivative", "differentiate"].contains(frame.call)
                        && frame.arguments.count == 4 && !frame.arguments[3].isEmpty
                let quoted = declaration.map { source[$0].first == "\"" || source[$0].first == "'" } ?? false
                for range in [operand, declaration].compactMap({ $0 }) where !range.isEmpty {
                    scopes.append(ScopeRegion(range: range, binder: binder, kind: signature.kind,
                                              binding: declaration?.lowerBound ?? operand.lowerBound,
                                              eliminatesBinder: eliminates,
                                              quotedBinder: quoted || constants.contains(binder.lowercased()) ||
                                                frame.call == "replace" && !nativeSymbols.contains(binder)))
                }
            }
        }
        var previous: Substring = ""
        for match in source.matches(of: token) where !match.0.allSatisfy(\.isWhitespace) {
            switch match.0 {
            case "(", "[", "{":
                let name = previous.lowercased()
                let contextual = match.0 == "[" || match.0 == "(" && readsSymbolicArguments(name)
                stack.append(Frame(call: match.0 == "(" && (calls[name] != nil || authored && Words.polynomialProducerVariables[name] != nil) ? name : "",
                                   start: match.range.upperBound, contextualStart: contextual ? match.range.upperBound : nil))
            case ",", ";":
                if let i = stack.indices.last {
                    stack[i].addArgument(ending: match.range.lowerBound, in: source)
                    stack[i].start = match.range.upperBound
                }
            case ")", "]", "}":
                if var frame = stack.popLast() { close(&frame, at: match.range.lowerBound) }
            default: break
            }
            previous = match.0
        }
        // The native reader also closes an omitted trailing parenthesis.
        while var frame = stack.popLast() { close(&frame, at: source.endIndex) }
        return scopes
    }

    /// Spaces between operands are cells only in bracket rows without top-level commas.
    static func matrixSpaces(in source: String) -> Set<String.Index> {
        guard source.contains("[") else { return [] }
        struct Row {
            var bracket: Bool
            var hasComma = false
            var spaces: [String.Index] = []
        }
        var stack: [Row] = [], cells: Set<String.Index> = []
        let tokens = source.matches(of: token)
        let operators = infixWords.union(["+", "-", "−", "*", "**", "/", "^", "⊕", "×", "÷", "⋅", "·"])
        func finishRow() {
            if let row = stack.last, row.bracket, !row.hasComma { cells.formUnion(row.spaces) }
        }
        for (i, token) in tokens.enumerated() {
            switch token.0 {
            case "[", "{", "(": stack.append(Row(bracket: token.0 == "["))
            case "]", "}", ")":
                finishRow()
                _ = stack.popLast()
            case "," where stack.last?.bracket == true: stack[stack.count - 1].hasComma = true
            case ";" where stack.last?.bracket == true:
                finishRow()
                stack[stack.count - 1] = Row(bracket: true)
            default:
                if stack.last?.bracket == true, token.0.allSatisfy(\.isWhitespace), i > 0, i + 1 < tokens.count {
                    let left = tokens[i - 1].0, right = tokens[i + 1].0
                    let signedCell = ["+", "-", "−"].contains(right) && i + 2 < tokens.count
                        && !tokens[i + 2].0.allSatisfy(\.isWhitespace)
                    if !["[", ",", ";"].contains(left), !["]", ",", ";"].contains(right),
                       !operators.contains(left.lowercased()), signedCell || !operators.contains(right.lowercased()) {
                        stack[stack.count - 1].spaces.append(token.range.lowerBound)
                    }
                }
            }
        }
        return cells
    }

    static func spacedArguments(_ source: String, isFunction: (String) -> Bool) -> (name: Substring, values: [Substring])? {
        guard let m = source.wholeMatch(of: /([A-Za-z]\w*)\s+(.+)/), isFunction(String(m.1)) else { return nil }
        let args = m.2.split(whereSeparator: \.isWhitespace).map { $0.last == "," ? $0.dropLast() : $0 }
        guard args.allSatisfy({ argument in
            if argument.wholeMatch(of: /[+\-−]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+\-−]?\d+)?/) != nil { return true }
            let unsigned = argument.first.map { "+-−".contains($0) } == true ? argument.dropFirst() : argument
            return unsigned.wholeMatch(of: token).flatMap { repetendParts($0.0) } != nil
        }) else { return nil }
        return (m.1, args)
    }

    private static func legacyLeadingForm(_ word: Substring) -> AnswerForm? {
        guard let target = Words.target(word), let id = target.id,
              [.hex, .binary, .decimal, .scientific, .latex, .code, .exact, .fraction, .combined, .factored].contains(id),
              !Words.participles.contains(target.key), !["factor", "factors", "prime", "primes"].contains(target.key) else { return nil }
        return AnswerForm(idOrLegacyAlias: id.rawValue)
    }

    static func isForm(_ word: Substring) -> Bool { Words.target(word) != nil }

    private static func seriesRemainder(in source: Substring) -> Range<String.Index>? {
        var depth = 0
        var previous: Substring?
        var candidate: Range<String.Index>?
        for token in source.matches(of: Self.token) where !token.0.allSatisfy(\.isWhitespace) {
            if let candidate, token.0 == "(" { return candidate }
            candidate = depth == 0 && token.0 == "O" && (previous == nil || previous == "+") ? token.range : nil
            if ["(", "[", "{"].contains(token.0) { depth += 1 }
            if [")", "]", "}"].contains(token.0) { depth -= 1 }
            previous = token.0
        }
        return nil
    }

    private static func isTopLevelEnd(_ source: Substring) -> Bool {
        var depth = 0
        for token in source.matches(of: Self.token) {
            if ["(", "[", "{"].contains(token.0) { depth += 1 }
            if [")", "]", "}"].contains(token.0) { depth -= 1 }
            if let quote = token.0.first, quote == "'" || quote == "\"", token.0.last != quote || token.0.count == 1 {
                return false
            }
        }
        return depth == 0
    }

    static func distanceSeparator(in source: Substring) -> Range<String.Index>? {
        guard let prefix = source.prefixMatch(of: Words.distancePrefix) else { return nil }
        var depth = 0
        for token in source[prefix.range.upperBound...].matches(of: Self.token) {
            switch token.0.lowercased() {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case "to" where depth == 0:
                if source[source.index(before: token.range.lowerBound)].isWhitespace,
                   token.range.upperBound == source.endIndex || source[token.range.upperBound].isWhitespace {
                    return token.range
                }
            default: break
            }
        }
        return nil
    }

    private static func distanceOperands(_ source: String) -> (String, String)? {
        guard let prefix = source.prefixMatch(of: Words.distancePrefix),
              LibraryEntry.byName["distance"]?.shipped == true,
              let cut = distanceSeparator(in: source[...]) else { return nil }
        let a = trimmed(source[prefix.range.upperBound..<cut.lowerBound])
        let b = trimmed(source[cut.upperBound...])
        guard !a.isEmpty, !b.isEmpty else { return nil }
        func point(_ text: Substring) -> String {
            if text.first == "(", closing(text) == text.indices.last,
               split(text.dropFirst().dropLast(), on: ",").count > 1 {
                return "[\(text.dropFirst().dropLast())]"
            }
            return String(text)
        }
        return (point(a), point(b))
    }

    static func unitWords(_ source: String) -> String {
        source.replacing(#/
            "(?:[^"\\]|\\.)*" | '(?:[^'\\]|\\.)*'
            | (?<constant>\b(?:speed\s+of\s+light|Planck\s+constant|gravitational\s+constant|
                Newtonian\s+constant\s+of\s+gravitation|fine[-\s]+structure\s+constant)\b)
            | Δ\s*°\s*(?<delta>[CF])\b
            | (?<temp>°\s*|\bdeg(?:rees?)?\s+)(?<scale>Celsius|Fahrenheit|[CF])\b
            | (?<unit>\b(?:fl(?:uid)?\s+oz|cu(?:bic)?\s+ft|nautical\s+miles?|light\s+years?|metric\s+tons?|(?:US|imperial)\s+gallons?)\b)
            /#.ignoresCase()) { m in
            if let constant = m.constant {
                switch Words.spelling(constant) {
                case "speed of light": return "SangiSpeedOfLight"
                case "planck constant": return "SangiPlanckConstant"
                default: return MeasuredConstants.constant(named: constant)?.uncertain ?? String(m.0)
                }
            }
            if let scale = m.delta, m.0.hasPrefix("Δ") { return "delta" + scale.uppercased() }
            if let scale = m.scale { return "°" + scale.prefix(1).uppercased() }
            guard let unit = m.unit?.lowercased().split(whereSeparator: \.isWhitespace).first else { return String(m.0) }
            return ["fl": "floz", "fluid": "floz", "cu": "ft^3", "cubic": "ft^3", "nautical": "nmi",
                    "light": "lightyear", "metric": "t", "us": "gal", "imperial": "gal_UK"][unit] ?? String(m.0)
        }
    }

    private static func matrixPhrases(_ source: String, isMatrix: (String) -> Bool) -> String {
        if let phrase = source.wholeMatch(of: /(?i)(determinant of|inverse of|row reduce|reduced row echelon form|matrix rank|null space|nullspace|kernel|eigenvalues|characteristic polynomial|matrix trace|trace of|conjugate transpose|hermitian transpose|transpose|length|magnitude)(\s+of)?\s+(.+)/) {
            let operand = String(phrase.3)
            let name = switch phrase.1.lowercased() {
            case "determinant of": "det"
            case "inverse of": "inv"
            case "matrix rank": "rank"
            case "nullspace", "null space", "kernel": "nullspace"
            case "eigenvalues": "eig"
            case "characteristic polynomial": "charpoly"
            case "trace of", "matrix trace": "trace"
            case "conjugate transpose", "hermitian transpose": "conjtranspose"
            case "transpose": "transpose"
            case "length", "magnitude": "norm"
            default: "rref"
            }
            if name != "norm" || phrase.2 != nil || operand.hasPrefix("[") || isMatrix(operand) {
                return "\(name)(\(operand))"
            }
        }
        if let power = source.wholeMatch(of: /(\[[^\n]+\]|[\p{L}_]\w*)\s*ᴴ/) {
            return "conjtranspose(\(power.1))"
        }
        if let phrase = source.wholeMatch(of: /(?i)(dot|cross) product(?:\s+of)?\s+(.+?)\s+and\s+(.+)/) {
            return "\(phrase.1.lowercased())(\(phrase.2), \(phrase.3))"
        }
        if let power = source.wholeMatch(of: /(\[[^\n]+\]|[\p{L}_]\w*)\s*(ᵀ|\^T)/),
           power.2 == "ᵀ" || power.1.hasPrefix("[") || isMatrix(String(power.1)) {
            return "transpose(\(power.1))"
        }
        return source
    }

    // Preserve comma-delimited observations before libqalculate flattens
    // vector-valued entries. Column and row matrix spellings keep their shape.
    private static func statisticsListOpenings(in source: String) -> Set<String.Index> {
        let lower = source.lowercased()
        guard ["cov", "quantile", "cor", "pearson", "linreg", "weightedmean", "dist"].contains(where: lower.contains)
        else { return [] }
        let calls = #/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\b(cov|covar|pcov|quantile|cor|corr|correl|pearson|linreg|weightedmean|distance|dist)\s*\(/#.ignoresCase()
        var openings = Set<String.Index>()
        for match in source.matches(of: calls) {
            guard let name = match.1 else { continue }
            let call = source[source.index(before: match.range.upperBound)...]
            guard let close = closing(call) else { continue }
            let count = name.lowercased() == "quantile" ? 1 : 2
            for argument in split(call[call.index(after: call.startIndex)..<close], on: ",").prefix(count) {
                let list = ungroup(argument)
                guard list.first == "[", list.last == "]" else { continue }
                let members = split(list.dropFirst().dropLast(), on: ",")
                if members.count > 1, members.contains(where: { ungroup($0).first != "[" }) {
                    openings.insert(list.startIndex)
                }
            }
        }
        return openings
    }

    // libqalculate's bracket parser drops each singleton wrapper. vector()
    // preserves the distinction between [a], [[a]], and a before argument checks.
    private static func rewriteNativeGroups(_ source: String) -> String {
        guard source.contains("[") || Words.polynomialProducerVariables.keys.contains(where: {
            source.range(of: $0, options: .caseInsensitive) != nil
        }) else { return source }
        struct Group {
            let open: Range<String.Index>
            let bracket: Bool
            let parent: Int?
            var close: Range<String.Index>?
            var multiple = false
            var otherSeparators = false
            var rewrite = false
            var formalVariableDefault: String?
            var commas: [String.Index] = []
        }
        let statisticsLists = statisticsListOpenings(in: source)
        let spaces = matrixSpaces(in: source)
        var groups: [Group] = []
        var stack: [Int] = []
        var previous: Substring = ""
        for token in source.matches(of: Self.token) where !token.0.allSatisfy(\.isWhitespace) || spaces.contains(token.range.lowerBound) {
            switch token.0 {
            case "[", "(", "{":
                let parent = stack.last
                stack.append(groups.count)
                groups.append(Group(open: token.range, bracket: token.0 == "[", parent: parent,
                                    formalVariableDefault: token.0 == "(" ? Words.polynomialProducerVariables[previous.lowercased()] : nil))
            case "]", ")", "}":
                if let index = stack.popLast(), token.0 == "]" || token.0 == ")" && groups[index].formalVariableDefault != nil {
                    groups[index].close = token.range
                }
            default:
                guard let index = stack.last else { break }
                if groups[index].bracket {
                    let otherSeparator = token.0 == ";" || token.0 == ":" || spaces.contains(token.range.lowerBound)
                    groups[index].multiple = groups[index].multiple || token.0 == "," || otherSeparator
                    groups[index].otherSeparators = groups[index].otherSeparators || otherSeparator
                }
                if groups[index].formalVariableDefault != nil, token.0 == ",", groups[index].commas.count < 2 {
                    groups[index].commas.append(token.range.upperBound)
                }
            }
            previous = token.0
        }
        var edits: [(Range<String.Index>, String)] = []
        for index in groups.indices {
            let group = groups[index]
            if let variable = group.formalVariableDefault,
               let end = group.close?.lowerBound ?? (stack.last == index ? source.endIndex : nil) {
                // Only the declaration is formal. Data entries still use session bindings.
                if let comma = group.commas.first, group.commas.count == 1 {
                    let declaration = Self.trimmed(source[comma..<end])
                    if let name = bareSymbol(declaration) {
                        edits.append((declaration.indicesRange, "\"\(name)\""))
                    }
                } else if group.commas.isEmpty, !Self.trimmed(source[group.open.upperBound..<end]).isEmpty {
                    edits.append((end..<end, ", \"\(variable)\""))
                }
            }
            let preservesStatisticsList = statisticsLists.contains(group.open.lowerBound) && !group.otherSeparators
            guard group.bracket, let close = group.close, !group.multiple || preservesStatisticsList,
                  !source[group.open.upperBound..<close.lowerBound].allSatisfy(\.isWhitespace)
            else { continue }
            if let parent = group.parent, groups[parent].bracket, !groups[parent].rewrite { continue }
            groups[index].rewrite = true
            edits.append((group.open, "vector("))
            edits.append((close, ")"))
        }
        guard !edits.isEmpty else { return source }
        var result = ""
        var cursor = source.startIndex
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            result += source[cursor..<range.lowerBound]
            result += replacement
            cursor = range.upperBound
        }
        return result + source[cursor...]
    }

    private static func rewriteCalls(_ s: String) -> String {
        s.replacing(#/
            "(?:[^"\\]|\\.)*" | '(?:[^'\\]|\\.)*'
            | (?<root>[²³⁴]√|∜)
            | (?<degrees>(?:\b[0-9]+\.[0-9]*|\.[0-9]+)(?:\([0-9]+\)|¯[0-9]+)|\d)(?!\d)\s*deg(?:rees?)?\b
            | (?<percent>%\s*of\b)
            | (?<differentiate>\bdifferentiate)\s*(?=\()
            | (?<left>(?:\b[0-9]+\.[0-9]*|\.[0-9]+)(?:\([0-9]+\)|¯[0-9]+)|\([^()]+\)|\b\d+(?:\.\d+)?(?:e[+\-−]?\d+)?|[\p{L}_]\w*)\s+(?<choice>choose|perm)\s+
              (?<right>[+\-−]?(?:[0-9]+\.[0-9]*|\.[0-9]+)(?:\([0-9]+\)|¯[0-9]+)|\([^()]+(?:\)|$)|[+\-−]?\d+(?:\.\d+)?(?:e[+\-−]?\d+)?|[\p{L}_]\w*)
            | (?<overload>\b(?:inv|pow))\s*(?=\()
            | (?<divisor>\b(?:σ|sigma|tau|d))\s*(?=\()
            | (?<prefix>\b|\d)factor(?:s|ize|ise)?\s*\(
            /#.ignoresCase()) { match in
            if let root = match.root {
                switch root {
                case "²√": return "√"
                case "³√": return "∛"
                default: return " sangiFourthRoot "
                }
            }
            if let degrees = match.degrees { return "\(degrees)°" }
            if match.percent != nil { return "% × " }
            if match.differentiate != nil { return "diff" }
            if let divisor = match.divisor { return ["σ", "sigma"].contains(divisor.lowercased()) ? "dsum" : "dcount" }
            if let left = match.left, let right = match.right {
                let operand = right.hasPrefix("(") && !right.hasSuffix(")") ? "\(right))" : String(right)
                return "\(match.choice?.lowercased() == "perm" ? "nPr" : "nCr")(\(left), \(operand))"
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

    /// The rest of the line after a verb at its front: "verb 360", "verb360", "Verb (360)", or "verb(360)" when that
    /// call occupies the rest of the line and holds one argument. The final parenthesis can be implicit.
    private static func verb(_ word: Regex<Substring>, in s: String, parens: Bool = true) -> String? {
        guard let m = s.prefixMatch(of: word.ignoresCase()) else { return nil }
        return verb(after: m.range.upperBound, in: s, parens: parens)
    }

    private static func verb(after end: String.Index, in s: String, parens: Bool = true) -> String? {
        let tail = s[end...]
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

extension Reading {
    struct ConditionAnnotation {
        let expression: String
        let conditions: [Condition]

        func diagnostic(in input: String) -> InputDiagnostic {
            let text = conditions.map(\.text).joined(separator: ", ")
            return .issue("Pasted with condition \(text)", in: input,
                          replacing: input.startIndex..<input.endIndex, with: expression,
                          label: "Paste expression only", example: "", error: false)
        }
    }

    static func conditionAnnotation(in input: String) -> ConditionAnnotation? {
        guard input.hasSuffix(")"), input.contains("≠") || input.contains(#"\neq"#) else { return nil }
        let latex = input.range(of: #" \quad ("#, options: .backwards)
        guard let separator = latex ?? input.range(of: "  (", options: .backwards),
              separator.lowerBound != input.startIndex,
              !input[input.index(before: separator.lowerBound)].isWhitespace else { return nil }
        var activeDepth = 0
        var start = separator.upperBound
        let end = input.index(before: input.endIndex)
        var clauses: [Substring] = []
        for index in input[start..<end].indices {
            switch input[index] {
            case "(":
                activeDepth += 1
                if activeDepth > 32 { return nil }
            case ")":
                activeDepth -= 1
                if activeDepth < 0 { return nil }
            case "," where activeDepth == 0:
                let next = input.index(after: index)
                guard next < end, input[next] == " ", clauses.count < 31 else { return nil }
                clauses.append(input[start..<index])
                start = input.index(after: next)
            default: break
            }
        }
        guard activeDepth == 0 else { return nil }
        clauses.append(input[start..<end])
        let relation = latex == nil ? " ≠ " : #" \neq "#
        var conditions: [Condition] = []
        for clause in clauses {
            let parts = clause.components(separatedBy: relation)
            guard parts.count == 2, parts[0].utf8.count <= 4096 else { return nil }
            let left = parts[0]
            let right = parts[1].replacingOccurrences(of: "−", with: "-")
            let predicate: Condition.Predicate
            if left.wholeMatch(of: /[\p{L}_][\p{L}\p{Nd}_]*/) != nil,
               right.wholeMatch(of: /-?[0-9]+(?:\/[1-9][0-9]*)?/) != nil, right.count <= 1235 {
                predicate = .init(kind: .notEqual, symbol: left, value: right)
            } else {
                guard right == "0", left == left.trimmingCharacters(in: .whitespaces),
                      left.wholeMatch(of: /[\p{L}\p{Nd}_.+−\-*×∕\/^()'", °]+/) != nil,
                      left.contains(where: \.isLetter) else { return nil }
                predicate = .init(kind: .nonzero, expression: left.replacingOccurrences(of: "−", with: "-"))
            }
            conditions.append(Condition(text: left + " ≠ " + right.replacingOccurrences(of: "-", with: "−"),
                                        vanished: true, predicate: predicate, showExplicitly: true))
        }
        let body = String(input[..<separator.lowerBound])
        if latex != nil {
            var parser = GuardedTeX(remaining: body[...])
            guard let expression = parser.read() else { return nil }
            return ConditionAnnotation(expression: expression, conditions: conditions)
        }
        return ConditionAnnotation(expression: body, conditions: conditions)
    }
}

/// Reads the math emitted around a guarded LaTeX suffix. No TeX commands run.
private struct GuardedTeX {
    var remaining: Substring

    mutating func read() -> String? {
        if case .input(let matrix)? = Reading.matrixPaste(String(remaining)) { return matrix }
        guard let expression = sequence(depth: 0), remaining.isEmpty else { return nil }
        return expression
    }

    private mutating func group(depth: Int) -> String? {
        guard remaining.popFirst() == "{",
              let inner = sequence(depth: depth + 1), remaining.popFirst() == "}" else { return nil }
        return inner
    }

    private mutating func sequence(depth: Int) -> String? {
        guard depth <= 32 else { return nil }
        var expression = ""
        while let character = remaining.first, character != "}" {
            remaining.removeFirst()
            switch character {
            case "{":
                guard let inner = sequence(depth: depth + 1), remaining.popFirst() == "}" else { return nil }
                expression += "(" + inner + ")"
            case "\\":
                if remaining.first == "," { remaining.removeFirst(); expression += " "; continue }
                let command = remaining.prefix(while: \.isLetter)
                remaining.removeFirst(command.count)
                switch command {
                case "left", "right": continue
                case "frac":
                    guard let numerator = group(depth: depth), let denominator = group(depth: depth) else { return nil }
                    expression += "((" + numerator + ")/(" + denominator + "))"
                case "sqrt", "operatorname", "mathrm":
                    guard let inner = group(depth: depth) else { return nil }
                    if command == "sqrt" { expression += "sqrt(" + inner + ")" }
                    else { expression += inner }
                case "approx": expression += "≈"
                case "pi": expression += "pi"
                case "infty": expression += "inf"
                case "cdot", "times": expression += "*"
                case "circ": expression += "°"
                case "arcsin": expression += "asin"
                case "arccos": expression += "acos"
                case "arctan": expression += "atan"
                case "sin", "cos", "tan", "sec", "csc", "cot", "sinh", "cosh", "tanh", "ln", "log", "exp", "min", "max", "gcd", "det":
                    expression += command
                default: return nil
                }
            default:
                expression.append(character)
            }
        }
        return expression.replacingOccurrences(of: "^(°)", with: "°")
    }
}
