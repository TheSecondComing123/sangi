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
    var codeLanguage: CodeLanguage?
    var decimalDigitCount = 0
    var value: EngineValue?
    var logReading: String?
    var references: Set<String> = []
    var diagnostic: InputDiagnostic?
    var baseTitle: String?
    var isQuantity = false
    var isReal = false
    var isFactored = false
    var isSolve = false
    var note: String?
    var resumable = false
    var hasDecimal = false
    var unfinished = false

    @MainActor var spoken: String {
        if case .solutions = tree { return tree?.spoken ?? text }
        return (approximate ? "approximately " : "") + (tree?.spoken ?? text)
    }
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
                  diagnosticInput: String? = nil, canonical: Bool = false, resuming: EngineValue? = nil, math: MathOptions = MathOptions()) async -> Answer {
        guard !Task.isCancelled else { return Answer(text: "", stopped: true) }
        let request = Request()
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    if let name = defining {
                        let message: String? = if ["e", "i", "π", "pi"].contains(name.lowercased()) {
                            "\(name) is a math constant"
                        } else if LibraryEntry.byName[name.lowercased()]?.arguments.isEmpty == false {
                            "`\(name)` is a function"
                        } else { nil }
                        if let message {
                            continuation.resume(returning: Answer(text: "", isError: true, message: message,
                                diagnostic: InputDiagnostic.from(message, in: diagnosticInput ?? expression)))
                            return
                        }
                    }
                    var flags: Int32 = 0
                    var digits: Int32 = 0
                    var tree: UnsafeMutablePointer<CChar>?
                    var message: UnsafeMutablePointer<CChar>?
                    var note: UnsafeMutablePointer<CChar>?
                    var value: OpaquePointer?
                    let reading = Reading(expression, hasAns: bindings["ans"] != nil,
                                          isFunction: { qalc_is_function($0) != 0 },
                                          arity: { name in
                                              let count = qalc_function_arity(name)
                                              return count < -1 ? nil : Int(count)
                                          }, math: math, variables: Set(bindings.keys), valueKind: { qalc_value_kind($0) })
                    let offset: Int
                    if defining != nil, let diagnosticInput, let equals = diagnosticInput.firstIndex(of: "=") {
                        offset = diagnosticInput[...equals].utf16.count
                    } else { offset = 0 }
                    if let issue = reading.diagnostic, issue.isError {
                        continuation.resume(returning: Answer(text: "", isError: true, message: issue.message,
                                                              diagnostic: issue.offset(by: offset)))
                        return
                    }
                    if reading.unfinished {
                        continuation.resume(returning: Answer(text: "", unfinished: true))
                        return
                    }
                    if reading.missingModulus {
                        let message = "mod needs a modulus"
                        continuation.resume(returning: Answer(text: "", isError: true, message: message,
                                                              diagnostic: InputDiagnostic.from(message, in: diagnosticInput ?? expression)))
                        return
                    }
                    var values = bindings
                    if let variable = reading.solveVariable ?? reading.calculusVariable { values.removeValue(forKey: variable) }
                    let (boundSource, aliases) = Self.bind(reading.expression, values: values, request: request)
                    let options = form.rawValue | (reading.factor ? 16 : 0) | (reading.expand ? 32 : 0)
                        | (unitPreview ? 64 : 0) | (canonical ? 128 : 0) | (reading.form == .factors ? 256 : 0)
                        | (reading.complex ? 512 : 0)
                        | (!reading.plotLabels.isEmpty ? 1024 : 0)
                        | (reading.factorField ? 2048 : 0)
                        | (math.degrees ? 4096 : 0) | (reading.validateXOR ? 8192 : 0)
                    if let resuming { qalc_request_resume(request.handle, resuming.handle) }
                    let text = withExtendedLifetime((bindings, resuming)) {
                        withUnsafeMutablePointer(to: &value) {
                            qalc_eval(request.handle, boundSource, Int32(options), Int32(clamping: math.decimalPlaces), &flags, &digits, &tree, &message, &note, captureValue ? $0 : nil)
                        }
                    }
                    defer { free(text); free(tree); free(message); free(note) }
                    let engineMessage = message.map { raw in
                        let message = String(cString: raw)
                        if message.hasPrefix("isn’t a unit at target"), Reading.percentChange(in: expression) != nil {
                            return "Percent change needs compatible units"
                        }
                        return message.replacing(/\bSangiScope_+\d+\b/) { token in
                            aliases.first { $0.value == token.0 }?.key ?? String(token.0)
                        }
                    }
                    let isError = flags & 4 != 0
                    let issue = isError ? nil : reading.diagnostic?.offset(by: offset)
                    let diagnostic = issue?.message ?? engineMessage
                    var node = tree.flatMap { MathNode(json: String(cString: $0)) }
                    if case .plot(var curves) = node, curves.count == reading.plotLabels.count {
                        for i in curves.indices { curves[i].label = reading.plotLabels[i] }
                        node = .plot(curves)
                    }
                    var answerText = text.map { String(cString: $0) } ?? ""
                    if let variable = reading.calculusVariable {
                        answerText = answerText.replacingOccurrences(of: "'\(variable)'", with: variable)
                    }
                    continuation.resume(returning: Answer(text: answerText,
                                                          approximate: flags & 1 != 0, isInteger: flags & 2 != 0,
                                                          isError: flags & 4 != 0, stopped: flags & 8 != 0,
                                                          message: diagnostic,
                                                          tree: node,
                                                          typed: reading.form, codeLanguage: reading.codeLanguage, decimalDigitCount: Int(digits),
                                                          value: value.map(EngineValue.init), logReading: reading.logReading, references: Set(aliases.keys),
                                                          diagnostic: issue ?? diagnostic.flatMap { InputDiagnostic.from($0, in: diagnosticInput ?? expression) },
                                                          baseTitle: reading.baseTitle, isQuantity: flags & 16 != 0,
                                                          isReal: flags & 32 != 0, isFactored: flags & 64 != 0,
                                                          isSolve: reading.solving, note: note.map { String(cString: $0) }, resumable: flags & 256 != 0,
                                                          hasDecimal: flags & 128 != 0))
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
        return Task.isCancelled ? Answer(text: "", stopped: true) : answer
    }

    private static func bind(_ expression: String, values: [String: EngineValue], request: Request) -> (String, [String: String]) {
        guard !values.isEmpty else { return (expression, [:]) }
        var prefix = "SangiScope_"
        while expression.contains(prefix) { prefix += "_" }
        var aliases: [String: String] = [:]
        let conversion = Reading.conversions(in: expression).first
        let tokens = expression.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        var unitContext = false
        var units = Set<String.Index>()
        for (i, token) in tokens.enumerated() where i > 0 {
            let previous = tokens[i - 1]
            let name = String(token.0)
            let afterNumber = previous.0.first?.isNumber == true && previous.range.upperBound < token.range.lowerBound
            let unitProduct = unitContext && ["/", "*", "·", "⋅", "×"].contains(previous.0)
            if afterNumber || unitProduct, token.0.wholeMatch(of: Reading.name) != nil,
               qalc_value_kind(name) == 1 {
                units.insert(token.range.lowerBound)
                unitContext = true
            } else if !["/", "*", "·", "⋅", "×", "^", "-", "−"].contains(token.0),
                      token.0.first?.isNumber != true {
                unitContext = false
            }
        }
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
            if let conversion, match.range.lowerBound >= conversion.lowerBound { return name }
            if Reading.isCall(expression, after: match.range.upperBound), qalc_is_function(name) != 0 { return name }
            if values[name] != nil {
                if units.contains(match.range.lowerBound) { return name }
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
        return (rewritten, aliases)
    }

    /// Native request creation and destruction are independent of the calculator, and cancellation is synchronized in CQalc.
    private final class Request: @unchecked Sendable {
        let handle = qalc_request_create()!
        deinit { qalc_request_destroy(handle) }
    }
}
