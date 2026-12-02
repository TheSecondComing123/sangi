import Foundation

struct MachineWord: Codable, Sendable, Equatable {
    let width: Int
    let isSigned: Bool

    var isValid: Bool { (1...64).contains(width) }
    var signedness: String { isSigned ? "signed" : "unsigned" }
    var title: String { "Binary (\(width)-bit)" }
    var phrase: String { "\(signedness) \(width)-bit binary" }

    init?(_ spelling: String) {
        if let match = spelling.wholeMatch(of: /(?:(signed|unsigned) )?([0-9]+)-bit binary/) {
            width = Int(match.2) ?? 0
            isSigned = match.1 == "signed"
        } else if let match = spelling.wholeMatch(of: /(u?)int(8|16|32|64)/) {
            width = Int(match.2) ?? 0
            isSigned = match.1.isEmpty
        } else { return nil }
    }

    func copy(_ text: String) -> String {
        let literal = Radix.plainCopy(text)
        return isSigned ? "fromtwos(\(literal), \(width))" : literal
    }
}

enum Radix {
    static var literal: Regex<Substring> { #/0(?:[xX](?:[0-9a-fA-F]+(?:\.(?!\.)[0-9a-fA-F]*)?|\.[0-9a-fA-F]+)(?:[pP][+−-]?[0-9]+)?|[bB](?:[01]+(?:\.(?!\.)[01]*)?|\.[01]+)|[oO](?:[0-7]+(?:\.(?!\.)[0-7]*)?|\.[0-7]+))/# }
    private static var prefix: Regex<Substring> { /0[xXbBoO]/ }
    private static var reader: Regex<Substring> { /(?:hex|bin|oct|base)/.ignoresCase() }
    private static let subscripts: [Character] = Array("₀₁₂₃₄₅₆₇₈₉")

    private struct Call {
        let name: Substring
        var start: String.Index
        var arguments: [Substring] = []

        mutating func addArgument(in source: String, ending end: String.Index) {
            if arguments.count < 4 { arguments.append(Reading.trimmed(source[start..<end])) }
        }

        func diagnostic(in source: String) -> InputDiagnostic? {
            guard let argument = arguments.first else { return nil }
            let key = name.lowercased()
            let printIndex = key == "oct" ? 1 : key == "base" ? 3 : 2
            if arguments.indices.contains(printIndex), !["", "0", "false"].contains(arguments[printIndex].lowercased()) {
                return nil
            }
            let base: Int?
            if key == "base" {
                guard arguments.count >= 2, !arguments[1].isEmpty else {
                    return .issue("Base needs digits and a radix from 2 to 36", in: source, on: name.indicesRange)
                }
                if arguments.count > 2, !["", "0"].contains(arguments[2]) { return nil } // native custom alphabet
                let radix = arguments[1]
                if let match = radix.wholeMatch(of: /([+−-]?[0-9]+)(?:\.0*)?/) {
                    guard let parsed = Int(match.1), (2...36).contains(parsed) else {
                        return .issue("Base needs a whole number from 2 to 36", in: source, on: radix.indicesRange)
                    }
                    base = parsed
                } else if radix.wholeMatch(of: /[+−-]?[0-9]+\.[0-9]+/) != nil {
                    return .issue("Base needs a whole number from 2 to 36", in: source, on: radix.indicesRange)
                } else {
                    base = nil // libqalculate resolves computed and vector radices
                }
            } else {
                base = key == "hex" ? 16 : key == "oct" ? 8 : 2
            }

            var digits = argument
            var quoted = false
            if let quote = digits.first, (quote == "\"" || quote == "'"), digits.last == quote, digits.count >= 2 {
                digits = digits.dropFirst().dropLast()
                quoted = true
            }
            if let sign = digits.first, "+−-".contains(sign) { digits = digits.dropFirst() }
            let available = base ?? 36
            let label = base.map { "base-\($0)" } ?? "radix"
            let prefixed = digits.prefixMatch(of: Radix.prefix)
            if let prefixed, let code = prefixed.0.last?.lowercased(),
               base == nil || base == (code == "b" ? 2 : code == "o" ? 8 : 16) {
                digits = digits[prefixed.range.upperBound...]
            }
            var hasPoint = false
            var hasDigit = false
            for index in digits.indices {
                let digit = digits[index]
                if digit == ".", !hasPoint { hasPoint = true; continue }
                // Retain the native unquoted arithmetic spelling, e.g. hex(1+2).
                if !quoted, hasDigit, "+−-*/^".contains(digit) { hasPoint = false; hasDigit = false; continue }
                guard let byte = digit.asciiValue, let value = Radix.digitValue(byte), value < available else {
                    return invalidDigit(digits[index...index], label: label, in: source)
                }
                hasDigit = true
            }
            return hasDigit ? nil : .issue("Add digits to \(name)", in: source, on: argument.isEmpty ? name.indicesRange : argument.indicesRange)
        }
    }

    private static func digitValue(_ byte: UInt8) -> Int? {
        switch byte {
        case 48...57: Int(byte) - 48
        case 65...90: Int(byte) - 55
        case 97...122: Int(byte) - 87
        default: nil
        }
    }

    static func diagnostic(in source: String) -> InputDiagnostic? {
        guard source.firstMatch(of: /0[xXbBoO]|(?:hex|bin|oct|base)\s*\(/.ignoresCase()) != nil else { return nil }
        let tokens = source.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        var stack: [Call?] = []
        for (i, token) in tokens.enumerated() {
            let end = token.range.lowerBound
            switch token.0 {
            case "(":
                let name = i > 0 ? tokens[i - 1].0 : ""
                stack.append(name.wholeMatch(of: reader) != nil ? Call(name: name, start: token.range.upperBound) : nil)
            case "[", "{": stack.append(nil)
            case ",", ";":
                if let top = stack.indices.last {
                    stack[top]?.addArgument(in: source, ending: end)
                    stack[top]?.start = token.range.upperBound
                }
            case ")", "]", "}":
                if stack.isEmpty { break }
                if var call = stack.removeLast() {
                    call.addArgument(in: source, ending: end)
                    if let issue = call.diagnostic(in: source) { return issue }
                }
            default:
                if token.0.first == "0", let issue = literalDiagnostic(source[end...], in: source) { return issue }
            }
        }
        // libqalculate completes an omitted closing parenthesis.
        for case var call? in stack.reversed() {
            call.addArgument(in: source, ending: source.endIndex)
            if let issue = call.diagnostic(in: source) { return issue }
        }
        return nil
    }

    private static func literalDiagnostic(_ tail: Substring, in source: String) -> InputDiagnostic? {
        guard let start = tail.prefixMatch(of: prefix) else { return nil }
        let label = switch start.0.last?.lowercased() {
        case "x": "hex"
        case "o": "octal"
        default: "binary"
        }
        let valid = tail.prefixMatch(of: literal)
        let end = valid?.range.upperBound ?? start.range.upperBound
        if end < source.endIndex, source[end].isLetter || source[end].isNumber || source[end] == "_" ||
            source[end] == "." && !source[end...].hasPrefix("..") {
            // A completed hex exponent can be followed by a decimal repetend operand.
            if source[end] == ".", label == "hex", valid?.0.contains(where: { $0 == "p" || $0 == "P" }) == true,
               let adjacent = source[end...].prefixMatch(of: Reading.token), Reading.repetendParts(adjacent.0) != nil {
                return nil
            }
            let range = end..<source.index(after: end)
            let edit = source[end].isLetter && valid != nil ? end..<end : nil
            return invalidDigit(source[range], label: label, in: source, insertingSpaceAt: edit)
        }
        if valid == nil, start.0 != "0B", label != "hex" || end < source.endIndex && !source[end].isWhitespace {
            return .issue("Add \(label) digits after \(start.0)", in: source, on: start.range)
        }
        return nil
    }

    private static func invalidDigit(_ digit: Substring, label: String, in source: String,
                                     insertingSpaceAt edit: Range<String.Index>? = nil) -> InputDiagnostic {
        .issue("`\(digit)` isn’t \(label == "octal" ? "an" : "a") \(label) digit", in: source, on: digit.indicesRange,
               replacing: edit, with: " ", label: "Add a space", example: "")
    }

    static func displayParts(_ text: String) -> (digits: Substring, base: Int)? {
        let magnitude = text.hasPrefix("−") || text.hasPrefix("-") ? text.dropFirst() : text[...]
        if let prefix = magnitude.prefixMatch(of: prefix), let code = prefix.0.last?.lowercased(),
           magnitude.wholeMatch(of: literal) != nil {
            let digits = magnitude.dropFirst(2)
            if code == "x", digits.contains(where: { $0 == "p" || $0 == "P" }) { return nil }
            return (digits, code == "b" ? 2 : code == "o" ? 8 : 16)
        }
        let suffix = magnitude.reversed().prefix { subscripts.contains($0) }
        guard !suffix.isEmpty, suffix.count <= 2 else { return nil }
        let base = suffix.reversed().reduce(0) { $0 * 10 + (subscripts.firstIndex(of: $1) ?? 0) }
        let digits = magnitude.dropLast(suffix.count)
        guard (2...36).contains(base), digits.wholeMatch(of: /[0-9A-Z]+(?:\.[0-9A-Z]+)?/) != nil else { return nil }
        return (digits, base)
    }

    static func plainCopy(_ text: String) -> String {
        guard let parts = displayParts(text) else { return text }
        let sign = text.hasPrefix("−") || text.hasPrefix("-") ? "-" : ""
        switch parts.base {
        case 2: return sign + "0b" + parts.digits
        case 8: return sign + "0o" + parts.digits
        case 16: return sign + "0x" + parts.digits
        default: return "base(\"\(sign)\(parts.digits)\", \(parts.base))"
        }
    }

    static func speech(_ text: String) -> String? {
        guard let parts = displayParts(text), parts.digits.count <= 80 else { return nil }
        let sign = text.hasPrefix("−") || text.hasPrefix("-") ? "minus " : ""
        return sign + parts.digits.map { $0 == "." ? "point" : String($0) }.joined(separator: " ") + ", base \(parts.base)"
    }
}
