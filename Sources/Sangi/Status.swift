import CQalc
import Foundation

/// The line under the input when something needs saying.
enum Status: Equatable {
    case error(AttributedString)
    case warning(AttributedString)
    case info(AttributedString)
    case working
    case workingForm(String)
    case stopped(String)

    var kind: String {
        switch self {
        case .error: "error"
        case .warning: "warning"
        case .info: "info"
        case .working, .workingForm: "working"
        case .stopped: "stopped"
        }
    }

    var isWorking: Bool { kind == "working" }

    static let complexAction = "Show complex solutions"

    static func mathematicalOutcome(_ answer: Answer) -> StatusInfo? {
        if answer.nativeStatus == QALC_STATUS_LIMIT_DNE {
            return StatusInfo(code: "limit-does-not-exist", message: "Limit does not exist")
        }
        if answer.nativeStatus == QALC_STATUS_DIVERGENT, answer.message == "Series diverges" {
            return StatusInfo(code: "divergent", message: "Series diverges")
        }
        return solveOutcome(answer)
    }

    static func solveOutcome(_ answer: Answer) -> StatusInfo? {
        guard answer.native?.kind == .solutions, let message = answer.message else { return nil }
        if answer.nativeStatus == QALC_STATUS_SEARCH_MISS {
            return StatusInfo(code: "search-miss", message: message)
        }
        if answer.nativeStatus == QALC_STATUS_UNCERTIFIED_BRACKET {
            return StatusInfo(code: "uncertified-bracket", message: message)
        }
        if answer.native?.coverage == .provedEmpty {
            return StatusInfo(code: "proved-empty", message: message,
                              action: answer.native?.complexRetry == true ? complexAction : nil)
        }
        return nil
    }

    static func complexFix(in input: String) -> InputDiagnostic {
        var body = Reading.trimmed(input[...])
        if body.last == "?" { body = Reading.trimmed(body.dropLast()) }
        if let filler = body.prefixMatch(of: Words.leadingFiller) {
            body = Reading.trimmed(body[filler.range.upperBound...])
        }
        let cut = Reading.solveAwareConversions(in: input, body: body).first
        let equation = Reading.trimmed(body[..<(cut?.lowerBound ?? body.endIndex)])
        let edit = equation.firstMatch(of: Words.equationField)?.range ?? equation.endIndex..<equation.endIndex
        return .issue("No real solutions", in: input, replacing: edit, with: " over ℂ",
                      label: complexAction, example: "", error: false)
    }

    private static let argumentRequirements = [
        "binomial": ("binomial", "two numbers"), "choose": ("binomial", "two numbers"),
        "ncr": ("binomial", "two numbers"), "comb": ("binomial", "two numbers"),
        "gcd": ("gcd", "two numbers"), "lcm": ("lcm", "two numbers"),
        "total": ("total", "values"), "add": ("total", "values"),
        "rand": ("rand", "a whole number"), "random": ("rand", "a whole number"),
        "perm": ("perm", "two numbers"), "npr": ("perm", "two numbers"),
    ]

    /// libqalculate's message in Sangi's words; nil for notes not worth a line.
    static func from(_ message: String, isError: Bool, input: String = "") -> Status? {
        if message == "Composite modulus", let mod = InputDiagnostic.modulus(in: input) {
            let operand = input[mod.operand].trimmingCharacters(in: .whitespaces)
            return .warning(AttributedString("\(operand) isn’t prime"))
        }
        if message == "mod needs a modulus" { return .error(markdown("`mod` needs a modulus")) }
        if message.hasPrefix("Diverges at ") || message == "Limit does not exist" { return .info(AttributedString(message)) }
        if message == "Couldn't find this limit" || message == "Couldn't verify this antiderivative" ||
            message == "Use an antiderivative as a whole-line command" ||
            message == "Use one antiderivative value at a time" {
            return .error(AttributedString(message))
        }
        if (!isError && (message.hasPrefix("Read as ") || message.hasPrefix("Pasted with condition ") || message.hasPrefix("Prime factors: "))) ||
            message == "No supported rewrite found" || message == "Continued fraction is not available yet" ||
            message == "Symbolic trig calculus in degrees isn't supported yet" {
            return .info(AttributedString(message))
        }
        if message.hasPrefix("Every "), message.hasSuffix(" is a solution") { return .warning(AttributedString(message)) }
        if !isError, message == "Integral assumed real" || message.hasPrefix("No unknown variable/symbol") { return nil }
        if let distribution = message.firstMatch(of: /^(normcdf|normsf|normpdf|norminv|binompmf|binomcdf|poissonpmf|poissoncdf) (.+)$/) {
            return .error(markdown("`\(distribution.1)` \(distribution.2)"))
        }
        if message.hasPrefix("Division by zero") { return .error(AttributedString("Division by zero")) }
        if let (kind, source, target) = InputDiagnostic.conversionIssue(message, in: input) {
            let text = switch kind {
            case "has no unit": source.isEmpty ? "Add a unit" : "\(source) has no unit"
            case "isn’t a unit": target.isEmpty ? "Choose a unit" : "`\(target)` isn’t a unit"
            default: String(kind)
            }
            return .error(markdown(text))
        }
        let missing = message.firstMatch(of: /You need at least \d+ arguments? \((.+)\) in function (.+?)\(\)/)
        let integer = message.firstMatch(of: /Argument \d+, .*?in (.+?)\(\) must be an integer(?: >= (\d+))?/)
        if let engineName = missing?.2 ?? integer?.1 {
            let key = engineName.lowercased()
            let family = argumentRequirements[key]?.0 ?? key
            let name = input.matches(of: Reading.token).first {
                let typed = $0.0.lowercased()
                return (argumentRequirements[typed]?.0 ?? typed) == family
            }?.0 ?? engineName
            let need: String
            if let integer {
                need = "a whole number" + (integer.2.map { " ≥ \($0)" } ?? "")
            } else if let wording = argumentRequirements[name.lowercased()]?.1 {
                need = wording
            } else {
                need = missing?.1.split(separator: ", ").map { word in
                    let n = word.lowercased()
                    return ("aeiou".contains(n.first ?? "x") ? "an " : "a ") + n
                }.joined(separator: " and ") ?? "a value"
            }
            return .error(markdown("`\(name)` needs " + need))
        }
        // libqalculate guesses at a misspelt name and carries on (2^1000 factors became a time in days): stop and ask instead
        if let m = message.firstMatch(of: /Did you mean "(.+)" \(instead of "(.+)"\)\?/) {
            return .error(markdown("Unknown name `\(m.2)`. Did you mean `\(m.1)`?"))
        }
        if let m = message.wholeMatch(of: /Unknown name "(.+)"/) { return .error(markdown("Unknown name `\(m.1)`")) }
        if !isError, let m = message.firstMatch(of: /Misplaced operator\(s\) "(.+)" ignored/) {
            return .warning(markdown("Ignored the extra `\(m.1)`"))
        }
        let text = markdown(message.hasSuffix(".") ? String(message.dropLast()) : message)
        return isError ? .error(text) : .warning(text)
    }

    var isError: Bool { if case .error = self { true } else { false } }

    private static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
