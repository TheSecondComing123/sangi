import CQalc
import Foundation

struct Answer: Sendable {
    var text: String
    var approximate = false
    var isInteger = false
    var isError = false
    var stopped = false       // aborted: by ⌘., by a newer edit, or after 30 s
    var message: String?      // libqalculate's first error, else its first warning
    var tree: MathNode?
    var typed: AnswerForm?    // a form asked for in the input: 255 to hex
    var decimalDigitCount = 0
    var value: EngineValue?
    var logReading: String?
    var references: Set<String> = []
    var diagnostic: InputDiagnostic?
}

/// Retains the calculator's exact result independently of the displayed form.
final class EngineValue: @unchecked Sendable {
    let handle: OpaquePointer
    init(_ handle: OpaquePointer) { self.handle = handle }
    deinit {
        let address = UInt(bitPattern: handle)
        Engine.queue.async { qalc_value_destroy(OpaquePointer(bitPattern: address)) }
    }
}

/// libqalculate is not thread-safe, so every evaluation runs on one serial queue, off the main thread.
final class Engine: Sendable {
    fileprivate static let queue = DispatchQueue(label: "sangi.engine", qos: .userInitiated)   // one for every Engine: they share one Calculator

    /// Evaluates exactly, then shows the result in `form` (exact, decimal, hex, binary or factors).
    func evaluate(_ expression: String, form: AnswerForm = .exact, unitPreview: Bool = false,
                  bindings: [String: EngineValue] = [:], captureValue: Bool = false, defining: String? = nil,
                  diagnosticInput: String? = nil) async -> Answer {
        guard !Task.isCancelled else { return Answer(text: "", stopped: true) }
        let request = Request()
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    if let name = defining, ["e", "i", "π", "pi"].contains(name.lowercased()) {
                        continuation.resume(returning: Answer(text: "", isError: true, message: "\(name) is a math constant"))
                        return
                    }
                    var flags: Int32 = 0
                    var digits: Int32 = 0
                    var tree: UnsafeMutablePointer<CChar>?
                    var message: UnsafeMutablePointer<CChar>?
                    var value: OpaquePointer?
                    let reading = Reading(expression, hasAns: bindings["ans"] != nil, isFunction: { qalc_is_function($0) != 0 })
                    if reading.missingModulus {
                        let message = "mod needs a modulus"
                        continuation.resume(returning: Answer(text: "", isError: true, message: message,
                                                              diagnostic: InputDiagnostic.from(message, in: diagnosticInput ?? expression)))
                        return
                    }
                    let (boundSource, references) = Self.bind(reading.expression, values: bindings, request: request)
                    let options = form.rawValue | (reading.factor ? 16 : 0) | (reading.expand ? 32 : 0) | (unitPreview ? 64 : 0)
                    let text = withExtendedLifetime(bindings) {
                        withUnsafeMutablePointer(to: &value) {
                            qalc_eval(request.handle, boundSource, Int32(options), &flags, &digits, &tree, &message, captureValue ? $0 : nil)
                        }
                    }
                    defer { free(text); free(tree); free(message) }
                    let diagnostic = message.map { String(cString: $0) }
                    continuation.resume(returning: Answer(text: text.map { String(cString: $0) } ?? "",
                                                          approximate: flags & 1 != 0, isInteger: flags & 2 != 0,
                                                          isError: flags & 4 != 0, stopped: flags & 8 != 0,
                                                          message: diagnostic,
                                                          tree: tree.flatMap { MathNode(json: String(cString: $0)) },
                                                          typed: reading.form, decimalDigitCount: Int(digits),
                                                          value: value.map(EngineValue.init), logReading: reading.logReading, references: references,
                                                          diagnostic: diagnostic.flatMap { InputDiagnostic.from($0, in: diagnosticInput ?? expression) }))
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
        return Task.isCancelled ? Answer(text: "", stopped: true) : answer
    }

    private static func bind(_ expression: String, values: [String: EngineValue], request: Request) -> (String, Set<String>) {
        guard !values.isEmpty else { return (expression, []) }
        var prefix = "SangiScope_"
        while expression.contains(prefix) { prefix += "_" }
        var aliases: [String: String] = [:]
        let conversion = expression.matches(of: Reading.token).first { token in
            if token.0 == "→" || token.0 == "->" { return true }
            let range = token.range
            return token.0.lowercased() == "to" && range.lowerBound > expression.startIndex && range.upperBound < expression.endIndex
                && expression[expression.index(before: range.lowerBound)].isWhitespace && expression[range.upperBound].isWhitespace
        }
        let conversionSource = conversion.map { expression[..<$0.range.lowerBound].trimmingCharacters(in: .whitespaces) }
        func bindName(_ name: String) -> String {
            guard let value = values[name] else { return name }
            if let alias = aliases[name] { return alias }
            let alias = prefix + String(aliases.count)
            aliases[name] = alias
            qalc_request_bind(request.handle, alias, value.handle)
            return alias
        }
        let rewritten = expression.replacing(Reading.token) { match in
            let name = String(match.0)
            if let conversion, match.range.lowerBound >= conversion.range.lowerBound { return name }
            if Reading.isCall(expression, after: match.range.upperBound), qalc_is_function(name) != 0 { return name }
            if values[name] != nil {
                if conversion != nil, conversionSource != name, qalc_value_kind(name) == 1 { return name }
                return bindName(name)
            }
            let letters = name.map(String.init)
            if letters.count > 1,
               letters.contains(where: { values[$0] != nil }),
               letters.allSatisfy({ values[$0] != nil || ["π", "e", "i", "x", "y", "z"].contains($0) }),
               qalc_is_function(name) == 0, qalc_value_kind(name) == 0 {
                return "(" + letters.map(bindName).joined(separator: "*") + ")"
            }
            return name
        }
        return (rewritten, Set(aliases.keys))
    }

    /// Native request creation and destruction are independent of the calculator, and cancellation is synchronized in CQalc.
    private final class Request: @unchecked Sendable {
        let handle = qalc_request_create()!
        deinit { qalc_request_destroy(handle) }
    }
}
