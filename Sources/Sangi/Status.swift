import Foundation

/// The line under the input when something needs saying.
enum Status: Equatable {
    case error(AttributedString)
    case warning(AttributedString)
    case working
    case stopped(String)

    /// libqalculate's message in Sangi's words; nil for notes not worth a line.
    static func from(_ message: String, isError: Bool, input: String = "") -> Status? {
        if message == "Composite modulus", let mod = InputDiagnostic.modulus(in: input) {
            let operand = input[mod.operand].trimmingCharacters(in: .whitespaces)
            return .warning(AttributedString("\(operand) isn’t prime"))
        }
        if message == "mod needs a modulus" { return .error(markdown("`mod` needs a modulus")) }
        if !isError, message == "Integral assumed real" { return nil }
        if message.hasPrefix("Division by zero") { return .error(AttributedString("Division by zero")) }
        if let m = message.firstMatch(of: /You need at least \d+ arguments? \((.+)\) in function (.+?)\(\)/) {
            let names = m.1.split(separator: ", ").map { name in
                let n = name.lowercased()
                return ("aeiou".contains(n.first ?? "x") ? "an " : "a ") + n
            }
            return .error(markdown("`\(m.2)` needs " + names.joined(separator: " and ")))
        }
        // libqalculate guesses at a misspelt name and carries on (2^1000 factors became a time in days): stop and ask instead
        if let m = message.firstMatch(of: /Did you mean "(.+)" \(instead of "(.+)"\)\?/) {
            return .error(markdown("Unknown name `\(m.2)`. Did you mean `\(m.1)`?"))
        }
        if let m = message.wholeMatch(of: /Unknown name "(.+)"/) { return .error(markdown("Unknown name `\(m.1)`")) }
        if !isError, let m = message.firstMatch(of: /Misplaced operator\(s\) "(.+)" ignored/) {
            return .warning(markdown("Ignored the extra `\(m.1)`"))
        }
        let text = AttributedString(message.hasSuffix(".") ? String(message.dropLast()) : message)
        return isError ? .error(text) : .warning(text)
    }

    var isError: Bool { if case .error = self { true } else { false } }

    private static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s)) ?? AttributedString(s)
    }
}
