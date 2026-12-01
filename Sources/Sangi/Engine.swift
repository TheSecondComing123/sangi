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
    var isPolynomial = false
    var polynomialForms: [AnswerForm] = []
    var polynomialForm: AnswerForm?
    var unfinished = false
    var native: NativeResultMetadata?
    var nativeStatus: QalcStatusCode?
    var writtenForm: FormID?
    var formConflict: [FormID] = []
    var checkpoint: EngineValue?

    @MainActor var spoken: String {
        if case .solutions = tree { return tree?.spoken ?? text }
        return (approximate ? "approximately " : "") + (tree?.spoken ?? text)
    }
}

struct NativeResultMetadata: Decodable, Sendable {
    let kind: ResultKind
    let retainedFidelity: Fidelity
    let displayFidelity: Fidelity
    let coverage: Coverage.Kind?
    let searchLower: String?
    let searchUpper: String?
    let conditions: [Condition]
    struct Offers: Decodable, Sendable {
        let integer, hasUnits, isReal, canFactor, hasDistinctDecimal, isAlgebra: Bool
        let algebraForms: [FormID]
        let algebraForm: FormID?
    }
    let offers: Offers
    let decimalDigits: Int
    let note: String?
}

/// The old engine output flags exist only at the bridge boundary.
private struct LegacyFlags {
    let approximate, integer, error, stopped, units, real, factored, distinctDecimal, resumable, polynomial: Bool
    let algebraForms: [AnswerForm]
    let algebraForm: AnswerForm?

    static func decode(_ bits: Int32) -> Self {
        let forms = AnswerForm.allCases.filter {
            $0.isPolynomial && bits & (1 << ($0.rawValue - AnswerForm.combined.rawValue + 10)) != 0
        }
        return Self(approximate: bits & 1 != 0, integer: bits & 2 != 0, error: bits & 4 != 0,
                    stopped: bits & 8 != 0, units: bits & 16 != 0, real: bits & 32 != 0,
                    factored: bits & 64 != 0, distinctDecimal: bits & 128 != 0,
                    resumable: bits & 256 != 0, polynomial: bits & 512 != 0,
                    algebraForms: forms, algebraForm: forms.first { $0.rawValue - 8 == Int(bits >> 15) })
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

    enum NativeOperation: Sendable { case evaluate, format }

    private let observeNative: (@Sendable (NativeOperation) -> Void)?

    init(observeNative: (@Sendable (NativeOperation) -> Void)? = nil) {
        self.observeNative = observeNative
    }

    /// Evaluates exactly, then shows the result in `form` (exact, decimal, hex, binary or factors).
    func evaluate(_ expression: String, form: AnswerForm = .exact, unitPreview: Bool = false,
                  bindings: [String: EngineValue] = [:], captureValue: Bool = false, defining: String? = nil,
                  diagnosticInput: String? = nil, canonical: Bool = false, resuming: EngineValue? = nil,
                  formatting: EngineValue? = nil, math: MathOptions = MathOptions()) async -> Answer {
        await run(expression, form: form, unitPreview: unitPreview, bindings: bindings, captureValue: captureValue,
                  defining: defining, diagnosticInput: diagnosticInput, canonical: canonical, resuming: resuming,
                  formatting: formatting, math: math)
    }

    func evaluate(_ input: EvaluationInput) async -> Resolution {
        await Resolver(engine: self).evaluate(input)
    }

    func evaluateRetaining(_ input: EvaluationInput) async -> Answer {
        await run(input.source, captureValue: true, canonical: true, math: input.math, typed: input)
    }

    func format(_ form: FormRequest, value: EngineValue, math: MathOptions) async -> Answer {
        await run("", formatting: value, math: math, formatRequest: form)
    }

    private func run(_ expression: String, form: AnswerForm = .exact, unitPreview: Bool = false,
                     bindings: [String: EngineValue] = [:], captureValue: Bool = false, defining: String? = nil,
                     diagnosticInput: String? = nil, canonical: Bool = false, resuming: EngineValue? = nil,
                     formatting: EngineValue? = nil, math: MathOptions, typed: EvaluationInput? = nil,
                     formatRequest: FormRequest? = nil) async -> Answer {
        guard !Task.isCancelled else { return Answer(text: "", stopped: true) }
        let request = Request()
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    guard qalc_request_cancelled(request.handle) == 0 else {
                        continuation.resume(returning: Answer(text: "", stopped: true))
                        return
                    }
                    guard expression.utf8.count <= EvaluationInput.maxBytes else {
                        continuation.resume(returning: Answer(text: "", isError: true, message: "Input is too large"))
                        return
                    }
                    if typed != nil, expression.utf8.contains(0) || expression.allSatisfy(\.isWhitespace) {
                        let message = expression.utf8.contains(0) ? "Input contains a null byte" : "Enter an expression"
                        continuation.resume(returning: Answer(text: "", isError: true, message: message))
                        return
                    }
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
                    func read(_ source: String) -> Reading {
                        Reading(source, hasAns: bindings["ans"] != nil,
                                isFunction: { qalc_is_function($0) != 0 },
                                arity: { name in
                                    let count = qalc_function_arity(name)
                                    return count < -1 ? nil : Int(count)
                                }, math: math, variables: Set(bindings.keys), valueKind: { qalc_value_kind($0) },
                                trackForms: typed != nil, externalForm: typed?.request?.form)
                    }
                    let reading = formatting == nil ? read(expression) : Reading("")
                    let offset: Int
                    if defining != nil, let diagnosticInput, let equals = diagnosticInput.firstIndex(where: { $0 == "=" || $0 == "＝" }) {
                        offset = diagnosticInput[...equals].utf16.count
                    } else { offset = 0 }
                    if let issue = reading.diagnostic, issue.isError {
                        continuation.resume(returning: Answer(text: "", isError: true, message: issue.message,
                                                              diagnostic: issue.offset(by: offset), writtenForm: reading.writtenForm))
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
                    let (boundSource, aliases) = Self.bind(formatting == nil ? reading.expression : expression,
                                                           values: values, request: request)
                    let nativeForm = if form == .exact, let typed = reading.form, typed.isPolynomial { typed } else { form }
                    let options = nativeForm.rawValue | (reading.factor ? 16 : 0) | (reading.expand ? 32 : 0)
                        | (unitPreview ? 64 : 0) | (canonical ? 128 : 0) | (reading.form == .factors ? 256 : 0)
                        | (reading.complex ? 512 : 0)
                        | (!reading.plotLabels.isEmpty ? 1024 : 0)
                        | (reading.factorField ? 2048 : 0)
                        | (math.degrees ? 4096 : 0) | (reading.validateXOR ? 8192 : 0)
                    if let resuming { qalc_request_resume(request.handle, resuming.handle) }
                    if let formatting, formatRequest == nil { qalc_request_format(request.handle, formatting.handle) }
                    if let start = reading.percentStart {
                        let (denominator, _) = Self.bind(start, values: values, request: nil, aliases: aliases)
                        qalc_request_percent_start(request.handle, denominator)
                    }
                    var metadata: NativeResultMetadata?
                    var nativeStatus: QalcStatusCode?
                    var checkpoint: EngineValue?
                    let text = withExtendedLifetime((bindings, resuming, formatting)) {
                        if typed != nil || formatRequest != nil {
                            let requested = reading.formConflict.isEmpty ? typed?.request?.form ?? reading.writtenForm : nil
                            let preferred = requested?.isAlgebra == true ? requested : nil
                            let authoredBase = reading.form == .base && reading.formConflict.isEmpty
                            var nativeOptions = Self.nativeOptions(form: formatRequest ?? FormRequest(preferred ?? .exact),
                                                                   reading: reading, canonical: canonical && !authoredBase, math: math)
                            var result = QalcEvalResult()
                            defer { qalc_eval_result_clear(&result) }
                            if let formatting {
                                self.observeNative?(.format)
                                qalc_format(request.handle, formatting.handle, &nativeOptions, &result)
                            } else {
                                self.observeNative?(.evaluate)
                                qalc_evaluate(request.handle, boundSource, &nativeOptions, &result)
                            }
                            if let json = result.metadata_json {
                                metadata = try? JSONDecoder().decode(NativeResultMetadata.self, from: Data(bytes: json, count: strlen(json)))
                            }
                            digits = Int32(clamping: metadata?.decimalDigits ?? 0)
                            nativeStatus = result.status_code
                            checkpoint = result.checkpoint.map(EngineValue.init)
                            result.checkpoint = nil
                            value = result.value
                            result.value = nil
                            tree = result.tree_json
                            result.tree_json = nil
                            message = result.message
                            result.message = nil
                            let text = result.text
                            result.text = nil
                            return text
                        }
                        return withUnsafeMutablePointer(to: &value) {
                            qalc_eval(request.handle, boundSource, Int32(options), Int32(clamping: math.decimalPlaces),
                                      &flags, &digits, &tree, &message, &note, captureValue ? $0 : nil)
                        }
                    }
                    defer { free(text); free(tree); free(message); free(note) }
                    let engineMessage: String? = message.map { raw -> String in
                        let message = String(cString: raw)
                        if Reading.percentChange(in: expression) != nil {
                            if message.hasPrefix("isn’t a unit at target") { return "Percent change needs compatible units" }
                            if message == "Division by zero" { return "Percent change needs a nonzero starting value" }
                        }
                        let namesByAlias = Dictionary(uniqueKeysWithValues: aliases.map { ($0.value, $0.key) })
                        return message.replacing(/\bSangiScope_+\d+\b/) { token -> String in
                            let alias = String(token.0)
                            return namesByAlias[alias] ?? alias
                        }
                    }
                    let flagsDecoded: LegacyFlags
                    if let metadata {
                        let offers = metadata.offers
                        flagsDecoded = LegacyFlags(
                            approximate: metadata.displayFidelity != .exact, integer: offers.integer,
                            error: nativeStatus == QALC_STATUS_ERROR, stopped: nativeStatus == QALC_STATUS_STOPPED || nativeStatus == QALC_STATUS_TIMEOUT,
                            units: offers.hasUnits, real: offers.isReal, factored: offers.canFactor,
                            distinctDecimal: offers.hasDistinctDecimal, resumable: checkpoint != nil, polynomial: offers.isAlgebra,
                            algebraForms: offers.algebraForms.compactMap { AnswerForm(idOrLegacyAlias: $0.rawValue) },
                            algebraForm: offers.algebraForm.flatMap { AnswerForm(idOrLegacyAlias: $0.rawValue) })
                    } else {
                        flagsDecoded = LegacyFlags.decode(flags)
                    }
                    let isError = flagsDecoded.error || nativeStatus == QALC_STATUS_ERROR
                    var issue = isError ? nil : reading.diagnostic?.offset(by: offset)
                    if engineMessage == "XOR needs whole numbers", math.caretIsXOR {
                        let cuts = Reading.conversions(in: expression)
                        let body = expression[..<(cuts.first?.lowerBound ?? expression.endIndex)]
                        let carets = body.matches(of: Reading.token).filter { $0.0 == "^" }
                        if carets.count <= 12 {
                            var fixes: [Range<String.Index>] = []
                            for caret in carets where qalc_request_cancelled(request.handle) == 0 {
                                var candidate = expression
                                candidate.replaceSubrange(caret.range, with: "**")
                                let replacement = read(candidate)
                                guard replacement.diagnostic?.isError != true else { continue }
                                let (source, _) = Self.bind(replacement.expression, values: values, request: nil, aliases: aliases)
                                var check: Int32 = 8
                                free(qalc_eval(request.handle, source, Int32(options) | 16384, 0, &check, nil, nil, nil, nil, nil))
                                if check == 0 { fixes.append(caret.range) }
                            }
                            let targetCarets = expression[body.endIndex...].matches(of: Reading.token).filter { $0.0 == "^" }
                            if carets.isEmpty, targetCarets.count == 1, let target = targetCarets.first {
                                var check: Int32 = 8
                                free(qalc_eval(request.handle, boundSource, Int32(options) | 16384, 0, &check, nil, nil, nil, nil, nil))
                                if check == 0 { fixes.append(target.range) }
                            }
                            if fixes.count == 1, let range = fixes.first {
                                issue = InputDiagnostic.issue("XOR needs whole numbers", in: expression, on: range,
                                                              replacing: range, with: "**").offset(by: offset)
                            }
                        }
                    }
                    let diagnostic = issue?.message ?? engineMessage
                    var node = tree.flatMap { MathNode(json: String(cString: $0)) }
                    if case .plot(var curves) = node {
                        for i in curves.indices {
                            if let index = Int(curves[i].label), reading.plotLabels.indices.contains(index) {
                                curves[i].label = reading.plotLabels[index]
                            }
                        }
                        node = .plot(curves)
                    }
                    var answerText = text.map { String(cString: $0) } ?? ""
                    if let variable = reading.calculusVariable {
                        answerText = answerText.replacingOccurrences(of: "'\(variable)'", with: variable)
                    }
                    let typed = if flagsDecoded.polynomial, reading.factor || reading.expand || reading.simplify || reading.form?.isPolynomial == true {
                        flagsDecoded.algebraForm
                    } else {
                        reading.form ?? (canonical && reading.factor && flagsDecoded.integer ? .factors : nil)
                    }
                    continuation.resume(returning: Answer(text: answerText,
                                                          approximate: flagsDecoded.approximate, isInteger: flagsDecoded.integer,
                                                          isError: isError, stopped: flagsDecoded.stopped,
                                                          message: diagnostic,
                                                          tree: node,
                                                          typed: typed, codeLanguage: reading.codeLanguage, decimalDigitCount: Int(digits),
                                                          value: value.map(EngineValue.init), logReading: reading.logReading, references: Set(aliases.keys),
                                                          diagnostic: issue ?? diagnostic.flatMap { InputDiagnostic.from($0, in: diagnosticInput ?? expression) },
                                                          baseTitle: reading.baseTitle, isQuantity: flagsDecoded.units,
                                                          isReal: flagsDecoded.real, isFactored: flagsDecoded.factored,
                                                          isSolve: reading.solving, note: metadata?.note ?? note.map { String(cString: $0) },
                                                          resumable: flagsDecoded.resumable, hasDecimal: flagsDecoded.distinctDecimal,
                                                          isPolynomial: flagsDecoded.polynomial, polynomialForms: flagsDecoded.algebraForms,
                                                          polynomialForm: flagsDecoded.algebraForm, native: metadata, nativeStatus: nativeStatus,
                                                          writtenForm: reading.writtenForm, formConflict: reading.formConflict, checkpoint: checkpoint))
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
        return Task.isCancelled ? Answer(text: "", stopped: true) : answer
    }

    private static func nativeOptions(form: FormRequest, reading: Reading, canonical: Bool, math: MathOptions) -> QalcEvalOptions {
        var options = QalcEvalOptions()
        options.form_id = form.form.nativeID
        options.degrees = math.degrees ? 1 : 0
        options.max_decimals = Int32(clamping: math.decimalPlaces)
        if case .places(let count) = form.parameter {
            options.parameter = QalcFormParameter(kind: QALC_PARAMETER_PLACES, value: Int32(clamping: count))
        }
        if reading.factor { options.mode |= QALC_MODE_FACTOR.rawValue }
        if reading.expand { options.mode |= QALC_MODE_EXPAND.rawValue }
        if canonical { options.mode |= QALC_MODE_CANONICAL.rawValue }
        if reading.form == .factors { options.mode |= QALC_MODE_TYPED_FACTORS.rawValue }
        if reading.complex { options.mode |= QALC_MODE_COMPLEX_ROOTS.rawValue }
        if !reading.plotLabels.isEmpty { options.mode |= QALC_MODE_PLOT.rawValue }
        if reading.factorField { options.mode |= QALC_MODE_FACTOR_FIELD.rawValue }
        if reading.validateXOR { options.mode |= QALC_MODE_VALIDATE_XOR.rawValue }
        return options
    }

    private static func bind(_ expression: String, values: [String: EngineValue], request: Request?, aliases existingAliases: [String: String] = [:]) -> (String, [String: String]) {
        guard !values.isEmpty else { return (expression, [:]) }
        var prefix = "SangiScope_"
        while expression.contains(prefix) { prefix += "_" }
        var aliases = existingAliases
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
            if let request { qalc_request_bind(request.handle, alias, value.handle) }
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
