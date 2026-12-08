import Foundation

struct InputDiagnostic: Equatable, Sendable {
    struct Fix: Equatable, Sendable {
        let label: String
        let example: String
        let spokenExample: String
        let range: NSRange
        let replacement: String

        var accessibilityName: String {
            spokenExample.isEmpty ? label : "\(label) \(spokenExample)"
        }
    }

    var range: NSRange?
    /// The first fix is the status row's button and ⌘↩; any others are in its pull-down.
    var fixes: [Fix] = []
    var message: String?
    var isError = false
    /// An assumption about ambiguous input, not a problem: shown as info, and ⌘↩ toggles to the other reading.
    var isReading = false

    var fix: Fix? { fixes.first }

    var code: String? {
        guard let message else { return nil }
        if message.hasPrefix("Put `"), message.hasSuffix("` after as, in or to") { return "form-needs-connector" }
        if message.hasPrefix("Unknown form or unit ") { return "unknown-form-or-unit" }
        if message.hasPrefix("Choose a unit or form after ") { return "missing-target" }
        if message.hasPrefix("Pick one: ") { return "pick-one" }
        if ["Decimal places must be ", "Significant figures must be ", "Nearest needs "].contains(where: message.hasPrefix) {
            return "invalid-precision"
        }
        if message == "No supported rewrite found" { return "no-supported-rewrite" }
        if message == "Write sum(f, k=a..b)" || message == "Write product(f, k=a..b)" { return "binder-ambiguous" }
        if message == "Choose the variable of integration" { return "integral-variable" }
        if message == "Matrix size limit is 32×32" { return "size-limit" }
        if message.hasPrefix("A temperature difference converts to ") { return "delta-target" }
        return nil
    }

    static func dateOffset(in input: String, source: Substring) -> Self? {
        guard let m = source.wholeMatch(of: /(?:today|tomorrow|yesterday|now)\s*[+−-]\s*(\d+(?:\.\d+)?)/.ignoresCase()) else { return nil }
        return issue("Add a duration, not a number", in: input, on: m.1.indicesRange,
                         replacing: m.1.indicesRange, with: "\(m.1) day")
    }

    static func issue(_ message: String, in input: String, on range: Range<String.Index>? = nil,
                      replacing edit: Range<String.Index>? = nil, with replacement: String = "",
                      label: String = "Change to", example: String? = nil, error: Bool = true) -> Self {
        let fix = edit.map {
            Fix(label: label, example: example ?? replacement, spokenExample: example ?? replacement,
                range: NSRange($0, in: input), replacement: replacement)
        }
        return Self(range: range.map { NSRange($0, in: input) }, fixes: fix.map { [$0] } ?? [], message: message, isError: error)
    }

    func offset(by offset: Int) -> Self { remapRanges { $0 + offset } }

    func remapRanges(_ position: (Int) -> Int) -> Self {
        func map(_ range: NSRange) -> NSRange {
            let start = position(range.location)
            return NSRange(location: start, length: position(NSMaxRange(range)) - start)
        }
        var result = self
        if let range { result.range = map(range) }
        result.fixes = fixes.map {
            Fix(label: $0.label, example: $0.example, spokenExample: $0.spokenExample,
                range: map($0.range), replacement: $0.replacement)
        }
        return result
    }

    static func pastedText(in source: String, isKnown: (String) -> Bool) -> Self? {
        let head = source.prefix(Reading.previewLimit)
        let lines = head.split(separator: " ").map { $0.drop(while: \.isWhitespace) }
        if let line = lines.first(where: { !$0.hasPrefix("#") }),
           line.prefixMatch(of: /(?:(?:async )?def +[A-Za-z_]\w* *\(|class +[A-Za-z_]\w* *(?:[:(])|from +[A-Za-z_.]+ +import\b|import +[A-Za-z_]\w*\b)/) != nil {
            return issue("Paste a math expression", in: source)
        }
        guard source.utf16.count > Reading.previewLimit else { return nil }
        if head.contains(where: { $0.utf16.count > Reading.previewLimit }) {
            return issue("Paste a math expression", in: source)
        }
        guard let words = head.prefixMatch(of: /\p{L}+(?: +\p{L}+){2,5}\b/),
              words.0.split(separator: " ").filter({ $0.count > 1 && !isKnown(String($0)) }).count >= 2 else { return nil }
        return issue("Paste a math expression", in: source)
    }

    static func check(_ input: String, cuts: [Range<String.Index>], body: Range<String.Index>, hasAns: Bool,
                      arity: (String) -> Int?, math: MathOptions = MathOptions(),
                      binderRanges: [Range<String.Index>] = []) -> Self? {
        let source = Reading.trimmed(input[body.lowerBound..<(cuts.first?.lowerBound ?? body.upperBound)])
        let tokens = source.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        if let definition = source.prefixMatch(of: /([\p{L}_][\p{L}\p{Nd}_]*)\s*\([^()]*\)\s*=(?!=)/),
           arity(String(definition.1)) == nil, Reading.systemEquations(source) == nil {
            return issue("Can't define functions yet", in: input, on: definition.1.indicesRange)
        }
        if let first = tokens.first, first.0 == "=" {
            return issue("Nothing before =", in: input, on: first.range,
                         replacing: input.startIndex..<(tokens.dropFirst().first?.range.lowerBound ?? input.endIndex),
                         label: "Remove", example: "=")
        }
        if !hasAns, let ans = tokens.first(where: { $0.0.lowercased() == "ans" }) {
            return issue("No answer yet", in: input, on: ans.range)
        }
        for (i, cut) in cuts.enumerated() {
            let target = Reading.trimmed(input[cut.upperBound..<(i + 1 < cuts.count ? cuts[i + 1].lowerBound : body.upperBound)])
            let form = Words.target(target, after: input[cut])
            if let base = (form?.phrase ?? target).wholeMatch(of: /(?:base|radix)\s+(.+)/.ignoresCase()) {
                if let n = Int(base.1), (2...36).contains(n) { continue }
                if ["pi", "π", "e"].contains(base.1.lowercased()) { continue }
                return issue("Base needs a whole number from 2 to 36", in: input, on: base.1.indicesRange,
                             replacing: base.1.indicesRange, with: "36", example: "base 36")
            }
            if form != nil || Words.precision(target, defaultPlaces: math.decimalPlaces) != nil { continue }
            let parts = target.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
            var powers: Set<Int> = []
            for j in parts.indices where ["^", "**"].contains(parts[j].0) {
                var k = j + 1
                let parens = parts.indices.contains(k) && parts[k].0 == "("
                if parens { k += 1 }
                let signed = parts.indices.contains(k) && ["-", "−", "+"].contains(parts[k].0)
                if signed { k += 1 }
                if parts.indices.contains(k), parts[k].0.allSatisfy({ $0.isASCII && $0.isNumber }),
                   !parens || parts.indices.contains(k + 1) && parts[k + 1].0 == ")" {
                    powers.formUnion((j + 1)...k)
                }
            }
            let reciprocal = parts.count >= 3 && parts[0].0 == "1" && ["/", "∕"].contains(parts[1].0)
            let invalid = parts.indices.filter { j in
                let part = parts[j].0
                if powers.contains(j) || reciprocal && j == 0 { return false }
                if j > 0, part.allSatisfy({ "⁰¹²³⁴⁵⁶⁷⁸⁹⁻".contains($0) }),
                   parts[j - 1].range.upperBound == parts[j].range.lowerBound { return false }
                if part == "+", j > 0, j + 1 < parts.count,
                   parts[j - 1].0.first?.isLetter == true, parts[j + 1].0.first?.isLetter == true { return false }
                return part.first?.isNumber == true || part.hasPrefix(".") || ["-", "−", "+"].contains(part)
            }
            if let first = invalid.first {
                var retained = String(target)
                for j in invalid.reversed() {
                    let range = NSRange(parts[j].range, in: target)
                    if let edit = Range(range, in: retained) { retained.removeSubrange(edit) }
                }
                retained = retained.replacing(/\(\s*\)/) { _ in "" }
                    .trimmingCharacters(in: CharacterSet(charactersIn: " */∕·⋅×+−-"))
                if let wrapped = retained.wholeMatch(of: /\(\s*([^()]*?)\s*\)/) { retained = String(wrapped.1) }
                let unit = retained.wholeMatch(of: /°?[\p{L}][\p{L}\p{N}_]*(?:\^(?:[+−-]?\d+|\([+−-]?\d+\)))?/) != nil
                let remove = !retained.contains(where: \.isLetter) && !retained.contains("°")
                if remove, input[cut].lowercased() == "into", Double(target) != nil {
                    return issue("Convert to a unit, not an amount", in: input, on: parts[first].range,
                                 replacing: source.startIndex..<target.endIndex, with: "\(source) / \(target)")
                }
                let before = Reading.trimmed(input[..<cut.lowerBound])
                return issue("Convert to a unit, not an amount", in: input, on: parts[first].range,
                             replacing: remove ? before.endIndex..<target.endIndex : unit ? target.indicesRange : nil,
                             with: remove ? "" : retained, label: remove ? "Remove" : "Change to",
                             example: remove ? String(input[cut.lowerBound..<target.endIndex]) : retained)
            }
        }

        if let cut = cuts.first(where: { input[$0] == "TO" }) ??
           tokens.first(where: { $0.0 == "TO" && $0.range != Reading.distanceSeparator(in: source) })?.range {
            return issue("Unknown name `TO`", in: input, on: cut, replacing: cut, with: "to")
        }
        let targetStarts = Set(cuts.compactMap { cut in input[cut.upperBound...].firstIndex { !$0.isWhitespace } })
        let allTokens = cuts.isEmpty ? tokens : input.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        for (i, t) in allTokens.enumerated() {
            let previous = i > 0 ? allTokens[i - 1].0 : ""
            if t.0 == "pt", t.range.lowerBound < source.endIndex, previous.last?.isNumber == true, let cut = cuts.last,
               input[cut.upperBound...].firstMatch(of: /^\s*(?:mL|L|gal|floz)\s*$/) != nil {
                return issue("`pt` is points", in: input, on: t.range)
            }
            if let unit = Reading.unitAliases[t.0.lowercased()],
               previous.last?.isNumber == true || targetStarts.contains(t.range.lowerBound),
               !Reading.isCall(input, after: t.range.upperBound) {
                return issue("Unknown name `\(t.0)`", in: input, on: t.range, replacing: t.range, with: unit)
            }
            if t.0 == "%", t.range.lowerBound < source.endIndex, previous.last.map({ $0.isLetter || $0.isNumber || ")]!".contains($0) }) != true {
                return issue("`%` needs a number before it", in: input, on: t.range,
                             replacing: previous == "%" ? t.range : nil, label: "Remove", example: "%")
            }
        }
        if let m = source.firstMatch(of: /\*{3,}/) {
            let extra = m.0.dropFirst(2)
            return issue("Extra `\(extra)`", in: input, on: extra.indicesRange,
                         replacing: extra.indicesRange, label: "Remove", example: String(extra))
        }
        if let m = source.wholeMatch(of: /.*%\s*(of)\s*/.ignoresCase()) {
            return issue("`of` needs an amount", in: input, on: m.1.indicesRange,
                         replacing: m.1.indicesRange, label: "Remove", example: "of")
        }
        if let m = source.matches(of: /(?<bounds>[+−-]?\b\d+(?:\.\d+)?\s*\.\.(?!\.)\s*[+−-]?\d+(?:\.\d+)?)/)
            .first(where: { match in !binderRanges.contains { $0.overlaps(match.range) } }) {
            let integral = source.prefixMatch(of: /(?:∫\s*|(?:int|integral|integrate)\s+)/.ignoresCase()) != nil
            if !integral || source[m.range.upperBound...].allSatisfy(\.isWhitespace) {
                return issue(integral ? "Add a function after \(m.bounds)" : "`..` marks integral bounds", in: input, on: m.bounds.indicesRange,
                             replacing: integral ? nil : m.bounds.indicesRange, with: m.bounds.replacingOccurrences(of: "..", with: "..."))
            }
        }
        for (number, tail) in zip(tokens, tokens.dropFirst()) where number.range.upperBound == tail.range.lowerBound {
            if let fraction = tail.0.prefixMatch(of: /\.[0-9]+/),
               number.0.wholeMatch(of: /[0-9]*\.?[0-9]+[eE][+−-]?[0-9]+/) != nil {
                return issue("The exponent after `e` must be whole", in: input, on: fraction.range)
            }
        }
        if let m = source.firstMatch(of: /^\.(\.)\d/) {
            return issue("Use `.` once", in: input, on: m.1.indicesRange, replacing: m.1.indicesRange,
                         label: "Remove", example: ".")
        }
        if let m = source.firstMatch(of: /(?:^|[^\w.+−-]|[^\w.][+−-])\d+\s*(\.{3}|…)\s*(?:$|[)\]},;])/) {
            return issue("`\(m.1)` needs digits after a decimal point", in: input, on: m.1.indicesRange,
                         replacing: m.1.indicesRange, label: "Remove", example: String(m.1))
        }
        if let dateOffset = dateOffset(in: input, source: source) { return dateOffset }
        if let m = source.wholeMatch(of: /([+−-]?\d+(?:\.\d+)?)\s*([A-Za-z]\w*)\s*([+−-]?\d+(?:\.\d+)?)/),
           !Reading.infixWords.contains(m.2.lowercased()), m.2.lowercased() != "x",
           (arity(String(m.2)) ?? 0) != 1,
           arity(String(m.2)) != nil || ["C", "P", "add"].contains(m.2) {
            let replacement = switch m.2 {
            case "C": "\(m.1) choose \(m.3)"
            case "P": "nPr(\(m.1), \(m.3))"
            default: "\(m.2)(\(m.1), \(m.3))"
            }
            return issue("`\(m.2)` goes before its arguments", in: input, on: m.2.indicesRange,
                         replacing: m.range, with: replacement)
        }
        if let m = source.wholeMatch(of: /\d+(?:\.\d+)?\s*(ft|m|h|lb|yd|kg|km|min)\s+(\d+(?:\.\d+)?)/) {
            let smaller = ["ft": "in", "m": "cm", "h": "min", "lb": "oz", "yd": "ft", "kg": "g", "km": "m", "min": "s"]
            let replacement = "\(m.2) \(smaller[String(m.1)]!)"
            return issue("Add a unit to \(m.2)", in: input, on: m.2.indicesRange, replacing: m.2.indicesRange, with: replacement)
        }
        if let syntax = callIssue(in: input, tokens: tokens.map { $0.0 }, source: source,
                                  arity: arity, binderRanges: binderRanges) { return syntax }
        if let reading = reading(in: input, source: source, math: math) { return reading }
        if source.wholeMatch(of: /[A-Za-z]+/) != nil, Reading.isForm(source) {
            return issue("`\(source)` needs a value", in: input, on: source.indicesRange)
        }
        return nil
    }

    /// Ambiguous input that evaluates: the earliest reading is said, with the other reading as its fix.
    private static func reading(in input: String, source: Substring, math: MathOptions) -> Self? {
        var readings: [(at: String.Index, issue: Self)] = []
        func read(_ message: String, at range: Range<String.Index>, replacing edit: Range<String.Index>,
                  with replacement: String, label: String = "Change to") {
            var found = Self.issue(message, in: input, replacing: edit, with: replacement, label: label, error: false)
            found.isReading = true
            readings.append((range.lowerBound, found))
        }
        if !math.degrees, let m = source.wholeMatch(of: /((sin|cos|tan|sec|csc|cot)\s+([+−-]?)(\d+))(?:\.0+)?/.ignoresCase()),
           let n = Int(m.4), n != 0, n.isMultiple(of: 15) {
            // A signed angle needs its own parentheses, or `sin -30°` is the angle −30°.
            read("In radians", at: m.range, replacing: m.range,
                 with: m.3.isEmpty ? "\(m.1)°" : "\(m.2)(\(m.3)\(m.4)°)")
        }
        if let m = source.wholeMatch(of: /(\d+(?:\.\d+)?)\s*%\s*(\d+(?:\.\d+)?|[xyz])/),
           let left = Double(m.1), Double(m.2).map({ $0 > left }) ?? true {
            read("Read % as mod", at: m.range, replacing: m.range, with: "\(m.1)% of \(m.2)")
        }
        if !math.caretIsXOR, let m = source.firstMatch(of: /(\b[\w.]+)\^([−+-]?(?:\d+(?:\.\d+)?|i|e|π|pi))(i|\s*(?:pi|π))\b(?!\s*\^)/) {
            let suffix = m.3 == "i" ? "i" : "π"
            read("Read as (\(m.1)^\(m.2))\(suffix)", at: m.range, replacing: m.range, with: "\(m.1)^(\(m.2)\(suffix))")
        }
        // libqalculate reads a whole number before a fraction as a mixed number: 3 1/2 = 7/2.
        if let m = source.matches(of: /(\d+) +(\d+)\/(\d+)(?![\w.(^])/).first(where: {
            startsFresh($0.range, in: source) && !besidePower($0.range, in: source)
        }) {
            read("Read as \(m.1) and \(m.2)/\(m.3)", at: m.range, replacing: m.range,
                 with: "\(m.1) × \(m.2)/\(m.3)", label: "Use")
        }
        // Implicit multiplication binds before division: 1/2x = 1/(2x).
        if let m = source.matches(of: /(\d+(?:\.\d+)?)\/(\d+(?:\.\d+)?)([\p{L}][\p{L}\p{N}_]*)(?![\w(^])/).first(where: {
               startsFresh($0.range, in: source) && source[..<$0.range.lowerBound].firstMatch(of: /\d +$/) == nil
                   && !isExponent($0.3, in: source) && !besidePower($0.range, in: source)
           }) {
            read("Read as \(m.1)/(\(m.2)\(m.3))", at: m.range, replacing: m.range, with: "(\(m.1)/\(m.2))\(m.3)", label: "Use")
        }
        return readings.min { $0.at < $1.at }?.issue
    }

    /// Swift Regex has no lookbehind: whether `range` starts its own number, not the tail of a name, number, group or power.
    private static func startsFresh(_ range: Range<String.Index>, in text: Substring) -> Bool {
        guard range.lowerBound > text.startIndex else { return true }
        let before = text[text.index(before: range.lowerBound)]
        return !(before.isLetter || before.isNumber || "_.)]^".contains(before))
    }

    /// Whether a power touches `range` across spaces, as in x^ 1/2x, x**1/2x or 3 1/2 ^2: a rewrite there would cut its operand.
    private static func besidePower(_ range: Range<String.Index>, in text: Substring) -> Bool {
        text[..<range.lowerBound].firstMatch(of: /(\^|\*\*)\s*$/) != nil
            || text[range.upperBound...].prefixMatch(of: /\s*(\^|\*\*)/) != nil
    }

    /// Whether the letters starting at `name` are the e of a number's exponent, as in 2e-3.
    private static func isExponent(_ name: Substring, in text: Substring) -> Bool {
        text[name.startIndex...].prefixMatch(of: /[eE][+−-]?\d/) != nil
    }

    /// Keep units and function application available while requiring an operator between arithmetic operands.
    static func implicitMultiplication(in expression: String, typed: String, variables: Set<String>,
                                       isFunction: (String) -> Bool, valueKind: (String) -> Int32) -> Self? {
        func missingSign(on range: Range<String.Index>) -> Self {
            issue("Use * for multiplication", in: typed, on: expression == typed ? range : nil)
        }
        let tokens = expression.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        let keywords = Reading.infixWords.union(["to", "in", "as", "into"])
        func isUnit(_ word: String) -> Bool { !variables.contains(word) && valueKind(word) == 1 }
        func isName(_ word: String) -> Bool {
            guard word.wholeMatch(of: Reading.name) != nil, !keywords.contains(word.lowercased()) else { return false }
            return word.count == 1 || variables.contains(word) || valueKind(word) == 2 || isFunction(word)
        }
        func isNumber(_ word: String) -> Bool { word.first?.isNumber == true || word.hasPrefix(".") && word.count > 1 }
        let cells = Reading.matrixSpaces(in: expression)
        let superscripts = "⁰¹²³⁴⁵⁶⁷⁸⁹⁻⁺"
        for (leftToken, rightToken) in zip(tokens, tokens.dropFirst()) {
            let left = String(leftToken.0), right = String(rightToken.0)
            if cells.contains(leftToken.range.upperBound) || right.allSatisfy({ superscripts.contains($0) }) { continue }
            if left == "%", isNumber(right) { continue }
            let leftOperand = isNumber(left) || isName(left) || isUnit(left)
                || left.allSatisfy { superscripts.contains($0) } || [")", "]", "!", "%", "°"].contains(left)
            let rightOperand = isNumber(right) || isName(right) || ["(", "[", "√"].contains(right)
            if leftOperand && rightOperand, !isUnit(right), !isFunction(left) {
                return missingSign(on: leftToken.range.upperBound..<rightToken.range.upperBound)
            }
        }
        let combined = tokens.first { token in
            let word = String(token.0)
            return word.count > 1 && word.allSatisfy { "xyzπei".contains($0) || variables.contains(String($0)) }
                && !variables.contains(word) && valueKind(word) == 0 && !isFunction(word)
        }
        return combined.map { missingSign(on: $0.range) }
    }

    private static func callIssue(in input: String, tokens: [Substring], source: Substring,
                                  arity: (String) -> Int?, binderRanges: [Range<String.Index>]) -> Self? {
        func checkCall(_ name: Substring, _ args: [Substring], range: Range<String.Index>) -> Self? {
            let key = name.lowercased()
            if let max = arity(String(name)), max > 0, args.count > max {
                let extras = args[max].startIndex..<(args.last?.endIndex ?? range.upperBound)
                let replacement = ["floor": "round", "ceil": "round", "trunc": "round", "atan": "atan2"][key]
                return issue("`\(name)` takes \(max) argument\(max == 1 ? "" : "s")", in: input, on: extras,
                             replacing: args.count == 2 && replacement != nil ? range : nil,
                             with: replacement.map { "\($0)(\(args.joined(separator: ", ")))" } ?? "")
            }
            if ["sum", "product"].contains(key), let first = args.first, args.count <= 3,
               !args.contains(where: { arg in binderRanges.contains(arg.indicesRange) }) {
                let scalars = args.count == 1 && first.hasPrefix("[") && first.hasSuffix("]")
                    ? first.dropFirst().dropLast().split(separator: ",").map(Reading.trimmed) : args
                let constants: Set<String> = ["e", "i", "pi", "π"]
                if !scalars.isEmpty, scalars.allSatisfy({
                    Reading.names(in: String($0)).isSubset(of: constants)
                        && !$0.hasPrefix("\"") && !$0.hasPrefix("'")
                }) {
                    let replacement = key == "sum" ? "total(\(scalars.joined(separator: ", ")))" : scalars.joined(separator: " × ")
                    return issue(key == "sum" ? "`sum` adds a term over a range" : "`product` multiplies a term over a range",
                                 in: input, on: name.indicesRange, replacing: range, with: replacement)
                }
            }
            return nil
        }
        if let args = Reading.spacedArguments(String(source), isFunction: { arity($0) != nil }),
           let name = tokens.first {
            let values = source[name.endIndex...].matches(of: /[^,\s]+/).map(\.0)
            if args.values.count == values.count, let issue = checkCall(name, values, range: source.indicesRange) { return issue }
        }
        for i in tokens.indices.dropLast() where tokens[i + 1] == "(" && arity(String(tokens[i])) != nil {
            var depth = 0
            var start = tokens[i + 1].endIndex
            var args: [Substring] = []
            var end = source.endIndex
            for t in tokens.dropFirst(i + 2) {
                if "([{".contains(t) { depth += 1 }
                if depth == 0, t == ")" || t == "," || t == ";" {
                    let arg = Reading.trimmed(input[start..<t.startIndex])
                    if !arg.isEmpty { args.append(arg) }
                    if t == ")" { end = t.endIndex; start = end; break }
                    start = t.endIndex
                }
                if ")]}".contains(t) { depth -= 1 }
            }
            if start < end {
                let arg = Reading.trimmed(input[start..<end])
                if !arg.isEmpty { args.append(arg) }
            }
            if let issue = checkCall(tokens[i], args, range: tokens[i].startIndex..<end) { return issue }
        }
        return nil
    }

    static func temperature(in input: String, readAs: String) -> Self? {
        guard input.contains("C") || input.contains("F"), !readAs.contains("°"), readAs.firstMatch(of: /\b(?:A|V|W|Ω|coulombs?|farads?|amperes?|volts?)\b/) == nil,
              Reading.conversions(in: input).isEmpty else { return nil }
        let tokens = input.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        for (left, unit) in zip(tokens, tokens.dropFirst()) where left.0.first?.isNumber == true && ["C", "F"].contains(unit.0) {
            return issue(unit.0 == "C" ? "`C` is coulombs" : "`F` is farads", in: input,
                         replacing: unit.range, with: "°" + unit.0, error: false)
        }
        return nil
    }

    static func emptySlot(in input: String) -> (expression: String, issue: Self)? {
        let tokens = input.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        var drops: [Range<String.Index>] = []
        for (i, token) in tokens.enumerated() where [",", ";"].contains(token.0) {
            let previous = i > 0 ? tokens[i - 1].0 : ""
            let next = i + 1 < tokens.count ? tokens[i + 1].0 : ""
            if previous.isEmpty || next.isEmpty || ["(", "[", ",", ";"].contains(previous)
                || [")", "]"].contains(next) {
                drops.append(token.range)
            }
        }
        guard let first = drops.first else { return nil }
        var expression = input
        for range in drops.reversed() { expression.removeSubrange(range) }
        return (expression, issue("Ignored the extra \(input[first])", in: input,
                                  replacing: drops.count == 1 ? first : nil, label: "Remove",
                                  example: String(input[first]), error: false))
    }

    private static let suggestedModulus = "10^9 + 7"

    static func modulus(in input: String) -> (keyword: Range<String.Index>, operand: Range<String.Index>)? {
        var depth = 0
        for token in input.matches(of: Reading.token) {
            switch token.0 {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case let word where ["mod", "modulo"].contains(word.lowercased()) && depth == 0:
                guard token.range.lowerBound > input.startIndex,
                      input[input.index(before: token.range.lowerBound)].isWhitespace,
                      token.range.upperBound == input.endIndex || input[token.range.upperBound].isWhitespace,
                      !input[..<token.range.lowerBound].allSatisfy(\.isWhitespace) else { continue }
                return (token.range, token.range.upperBound..<input.endIndex)
            default: break
            }
        }
        return nil
    }

    static func deltaTarget(_ message: String, in input: String) -> Self? {
        guard let match = message.wholeMatch(of: /delta-target at ([0-9]+) (Δ°[CF])/),
              let index = Int(match.1) else { return nil }
        let replacement = String(match.2)
        let targets = Reading.unitTargets(in: input)
        let target = targets.indices.contains(index) ? targets[index].indicesRange : nil
        return issue("A temperature difference converts to \(replacement)", in: input,
                     replacing: target, with: replacement, label: "Change to \(replacement)", example: "", error: false)
    }

    static func conversionIssue(_ message: String, in input: String) -> (kind: Substring, source: Substring, target: Substring)? {
        guard let issue = message.wholeMatch(of: /(has no unit|isn’t a unit|Convert to one unit|Can't convert to incompatible units)(?: at target (\d+))?/) else { return nil }
        let cuts = Reading.conversions(in: input)
        guard let first = cuts.first else { return (issue.1, "", "") }
        let equals = Reading.assignment(in: input).flatMap { _ in input.firstIndex(of: "=") }
        let source = Reading.trimmed(input[(equals.map { input.index(after: $0) } ?? input.startIndex)..<first.lowerBound])
        let targets = Reading.unitTargets(in: input, cuts: cuts)
        let index = issue.2.flatMap { Int($0) } ?? 0
        return (issue.1, source, targets.indices.contains(index) ? targets[index] : "")
    }

    static func from(_ message: String, in input: String) -> Self? {
        func span(_ part: Substring?) -> Range<String.Index>? {
            part.map { $0.startIndex..<$0.endIndex }
        }
        if let mod = modulus(in: input) {
            if message == "Can't take mod 0" {
                return issue(message, in: input, on: Reading.trimmed(input[mod.operand]).indicesRange)
            }
            if message == "mod needs a modulus" {
                let replacement = Reading.usesWholeModulus(input[..<mod.keyword.lowerBound]) ? suggestedModulus : "(\(suggestedModulus))"
                return Self(range: NSRange(mod.keyword, in: input),
                            fixes: [Fix(label: "Add", example: "mod " + suggestedModulus, spokenExample: "mod 10 to the 9 plus 7",
                                     range: NSRange(mod.operand, in: input), replacement: " " + replacement)])
            }
            if message == "Composite modulus" {
                return Self(fixes: [Fix(label: "Change to", example: suggestedModulus, spokenExample: "10 to the 9 plus 7",
                                        range: NSRange(mod.operand, in: input), replacement: " " + suggestedModulus)])
            }
        }
        if message.contains("temperature"),
           let temperature = input.matches(of: /Δ?°\s*[CF]|\bK\b/).last {
            return issue(message, in: input, on: temperature.range)
        }
        if message == "Can't take mod 0",
           let zero = input.firstMatch(of: /(?:%|,)\s*(0+(?:\.0*)?)/) {
            return issue(message, in: input, on: zero.1.indicesRange)
        }
        let range: Range<String.Index>?
        if let (kind, source, target) = conversionIssue(message, in: input) {
            guard !source.isEmpty, !target.isEmpty else { return nil }
            if kind == "has no unit" {
                return issue(String(kind), in: input, on: source.indicesRange)
            }
            if kind == "Convert to one unit",
               let second = target.firstMatch(of: /([^\s+,]+)(?:\s*(?:\+|,|\band\b)\s*|\s+)(\S+)/) {
                return issue(String(kind), in: input, on: second.2.indicesRange,
                             replacing: target.indicesRange, with: String(second.1))
            }
            if kind == "Can't convert to incompatible units" || kind == "isn’t a unit"
                || kind == "Convert to one unit" {
                if kind == "Can't convert to incompatible units",
                   let g = source.matches(of: Reading.token).last(where: { $0.0 == "g" }),
                   ["N", "m/s^2", "m/s²"].contains(String(target)) {
                    return issue(String(kind), in: input, on: g.range, replacing: g.range, with: "g0")
                }
                return issue(String(kind), in: input, on: target.indicesRange)
            }
        }
        // A letter right after a number is read as a unit (2t is 2 tonnes); with * it's a variable.
        if message == "Can't add quantities with different units",
           let m = input.matches(of: /(\d+(?:\.\d+)?) ?([A-Za-z])(?![\w(])/).first(where: {
               startsFresh($0.range, in: input[...]) && !isExponent($0.2, in: input[...]) && !"xyzei".contains($0.2)
           }) {
            return issue(message, in: input, on: m.2.indicesRange, replacing: m.range, with: "\(m.1)*\(m.2)",
                         label: "Use \(m.2) as a variable", example: "")
        }
        if message.hasSuffix(" is a function"), let assignment = Reading.assignment(in: input),
           let name = input.matches(of: Reading.token).first(where: { $0.0 == assignment.name }) {
            return issue(message, in: input, on: name.range)
        }
        if let name = message.firstMatch(of: /Did you mean ".+" \(instead of "(.+)"\)\?/)?.1
            ?? message.wholeMatch(of: /Unknown name "(.+)"/)?.1
            ?? message.firstMatch(of: /in function (.+?)\(\)/)?.1
            ?? message.firstMatch(of: /Misplaced operator\(s\) "(.+)" ignored/)?.1 {
            let matches = input.matches(of: Reading.token).filter { $0.0.lowercased() == name.lowercased() }
            range = matches.count == 1 ? matches.first?.range : nil
        } else if message.hasPrefix("Division by zero") {
            range = span(input.firstMatch(of: #/[/÷]\s*(0)(?![\d.])/#)?.1)
        } else if message.hasPrefix("Can't add ") || message.hasPrefix("Can’t add ") {
            // For a two-term sum the second quantity is the conflicting source operand.
            range = span(input.wholeMatch(of: #/[^+]+\+\s*(\d[\d.]*\s*[\p{L}°][\p{L}\p{N}°/^−-]*)\s*/#)?.1)
        } else {
            range = nil
        }
        return range.map { Self(range: NSRange($0, in: input)) }
    }
}
