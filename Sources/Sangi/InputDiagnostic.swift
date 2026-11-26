import Foundation

struct InputDiagnostic: Equatable, Sendable {
    struct Fix: Equatable, Sendable {
        let label: String
        let example: String
        let spokenExample: String
        let range: NSRange
        let replacement: String
    }

    var range: NSRange?
    var fix: Fix?

    private static let suggestedModulus = "10^9 + 7"

    static func modulus(in input: String) -> (keyword: Range<String.Index>, operand: Range<String.Index>)? {
        var depth = 0
        for token in input.matches(of: Reading.token) {
            switch token.0 {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case let word where word.lowercased() == "mod" && depth == 0:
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

    static func from(_ message: String, in input: String) -> Self? {
        func span(_ part: Substring?) -> Range<String.Index>? {
            part.map { $0.startIndex..<$0.endIndex }
        }
        if let mod = modulus(in: input) {
            if message == "mod needs a modulus" {
                let replacement = Reading.usesWholeModulus(input[..<mod.keyword.lowerBound]) ? suggestedModulus : "(\(suggestedModulus))"
                return Self(range: NSRange(mod.keyword, in: input),
                            fix: Fix(label: "Add", example: "mod " + suggestedModulus, spokenExample: "mod 10 to the 9 plus 7",
                                     range: NSRange(mod.operand, in: input), replacement: " " + replacement))
            }
            if message == "Composite modulus" {
                return Self(fix: Fix(label: "Change to", example: suggestedModulus, spokenExample: "10 to the 9 plus 7",
                                     range: NSRange(mod.operand, in: input), replacement: " " + suggestedModulus))
            }
        }
        let range: Range<String.Index>?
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
        } else if message == "Can't convert to incompatible units" {
            range = span(input.firstMatch(of: /(?:\s+(?:to|into|in|as)\s+|→\s*|->\s*)(\S.*\S|\S)\s*$/.ignoresCase())?.1)
        } else {
            range = nil
        }
        return range.map { Self(range: NSRange($0, in: input)) }
    }
}
