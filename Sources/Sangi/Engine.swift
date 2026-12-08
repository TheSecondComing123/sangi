import CQalc
import Foundation
import OSLog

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
    var retainedFidelity: Fidelity = .exact
    var conditions: [Condition] = []
    var native: NativeResultMetadata?
    var nativeStatus: QalcStatusCode?
    var wordSpans: [Reading.WordSpan] = []
    var draftTarget = false
    var writtenForm: FormID?
    var mixedUnits: MixedUnits?
    var machineWord: MachineWord?
    var verifiedMachineWord = false
    var verifiedFractionRadix: Int?
    var precision: FormRequest.Parameter?
    var formConflict = false
    var checkpoint: EngineValue?
    var intent: LineIntent = .evaluate
    var codeViews: [CodeLanguage: String] = [:]
    var equivalentAlgebra: Int = 0
    var deferredAlgebra: Int = 0
    var supportsRoman = false
    var scalarNotation: Reading.ScalarNotation = .none
    var isDefiniteCalculus = false

    var kind: ResultKind { value?.temporal?.kind ?? native?.kind ?? .other }
    var coverage: Coverage? { value?.temporal != nil ? .complete : Coverage.from(native, answer: text) }

    var authoredForm: AnswerForm? {
        guard typed == .base else { return typed }
        if baseTitle == "Octal" { return .octal }
        if baseTitle == "Roman" { return .roman }
        return .base
    }

    var mixedUnitsRequest: FormRequest? {
        mixedUnits.map { FormRequest(.mixedUnits, parameter: .mixedUnits($0)) }
    }

    var radixRequest: FormRequest? {
        guard let baseTitle else { return nil }
        if baseTitle == "Octal" { return FormRequest(.octal) }
        if baseTitle == "Roman" { return FormRequest(.roman) }
        if baseTitle.hasPrefix("Base "), let base = Int(baseTitle.dropFirst(5)), (2...36).contains(base) {
            return FormRequest(.base, parameter: .base(base))
        }
        return FormRequest(.base)
    }

    var numericRadixRequest: FormRequest? {
        if authoredForm == .hex || authoredForm == .binary { return authoredForm.map { FormRequest($0.id) } }
        guard let request = radixRequest, request.form == .octal || request.parameter != nil else { return nil }
        return request
    }
    var solveAlternatives: [String] { native?.solveAlternatives ?? [] }

    var partialSolve: Bool { native?.kind == .solutions && native?.coverage == .partial }
    var isAffineSystem: Bool { native?.affineSystem == true }
    var isCharacteristicPolynomial: Bool { native?.characteristicPolynomial == true }
    var isBracketedSolve: Bool { native?.bracketedSolve == true }
    var isRealSet: Bool {
        if case .realSet = tree { return true }
        return false
    }
    var bracketScope: BracketScope? {
        guard isBracketedSolve, let lower = native?.searchLower, let upper = native?.searchUpper else { return nil }
        return BracketScope(lower: lower, upper: upper, certified: native?.coverage == .bracketed,
                            lowerTree: native?.bracketLowerTree.flatMap(MathNode.init(json:)),
                            upperTree: native?.bracketUpperTree.flatMap(MathNode.init(json:)))
    }

    var spokenSolveAlternatives: [String] {
        solveAlternatives.map {
            $0.replacing(/all ([^ ]+) ∈ ℝ/) { "all real values of \($0.1)" }
                .replacing(/all ([^ ]+) ∈ ℂ/) { "all complex values of \($0.1)" }
                .replacingOccurrences(of: " = ", with: " equals ")
                .replacingOccurrences(of: " ≠ ", with: " does not equal ")
        }
    }

    var matrixForm: AnswerForm? {
        switch native?.matrixForm {
        case "rref": .rref
        case "basis": .basis
        case "residues": .residues
        case "rank": .exact
        default: nil
        }
    }

    var isBusy: Bool { nativeStatus == QALC_STATUS_BUSY }
    var isUndefinedMatrixOperation: Bool {
        nativeStatus == QALC_STATUS_UNDEFINED &&
            (message == "Matrix is singular" || message?.hasPrefix("Matrix has no inverse mod ") == true)
    }
    var isUndefinedComparison: Bool { intent == .compare && nativeStatus == QALC_STATUS_UNDEFINED }
    var isUndecidable: Bool { nativeStatus == QALC_STATUS_UNDECIDABLE }
    var isInconclusivePrimeSearch: Bool {
        nativeStatus == QALC_STATUS_PRIME_SEARCH_BUDGET || nativeStatus == QALC_STATUS_PROBABLE_PRIME
    }

    func normalEndpointNote(for shown: Answer, form: FormID) -> String? {
        guard let tail = native?.normalTail else { return nil }
        let endpoint = if form == .percent {
            shown.text.wholeMatch(of: /(?:0|100)(?:\.0+)?%/) != nil
        } else {
            shown.text.wholeMatch(of: /(?:0|1)(?:\.0+)?(?:[Ee][+−-]?0+)?/) != nil
        }
        return endpoint ? Resolver.displayExponents(tail) : nil
    }
    var visibleConditions: [Condition] { conditions.filter(\.vanished) }
    var conditionText: String? { Self.conditionText(visibleConditions) }
    static func conditionText(_ visible: [Condition]) -> String? {
        guard !visible.isEmpty else { return nil }
        let text = visible.map(\.text).joined(separator: ", ")
        return text.utf8.count <= 180 ? text : "Original denominators must be nonzero"
    }

    var isEstimate: Bool { retainedFidelity == .estimate || !isDefiniteCalculus && note?.hasPrefix("≈ ") == true }
    var usedNumericalFallback: Bool { retainedFidelity != .exact && note == "Evaluated numerically" }

    func copyApproximation(form: FormID, fidelity: Fidelity, input: String) -> Bool {
        isEstimate || fidelity != .exact && (native?.normalTail != nil || native?.distribution == true ||
            native?.pairedScalar == true || native?.certifiedSpectrum == true || native?.exactErf == true ||
            form == .dms || form == .continuedFraction || input.hasPrefix("≈ ") ||
            usedNumericalFallback)
    }
    var searchRange: String? {
        if isBracketedSolve { return nil }  // The native snapshot owns both bounds and proof.
        if let lower = native?.searchLower, let upper = native?.searchUpper {
            return lower.replacingOccurrences(of: "-", with: "−") + "…" + upper
        }
        let range = note?.wholeMatch(of: /[0-9]+ (?:real roots?|candidates?) in (−?[0-9]+…−?[0-9]+)/)
        return range.map { String($0.1) }
    }

    @MainActor var spoken: String {
        switch tree {
        case .solutions, .solutionSet, .lineFit: return tree?.spoken ?? text
        default: break
        }
        return (approximate ? "approximately " : "") + (tree?.spoken ?? text)
    }
}

struct BracketScope: Sendable {
    let lower: String
    let upper: String
    let certified: Bool
    let lowerTree: MathNode?
    let upperTree: MathNode?

    @MainActor var spoken: String {
        (certified ? "root exists, " : "candidate, ") +
            "searched from \(lowerTree?.spoken ?? lower) to \(upperTree?.spoken ?? upper)"
    }

    func copySuffix(latex: Bool) -> String {
        if !latex { return "  (\(certified ? "on" : "candidate on") [\(lower), \(upper)])" }
        let a = lowerTree?.latex ?? MathNode.number(lower).latex
        let b = upperTree?.latex ?? MathNode.number(upper).latex
        let label = certified ? "on" : "candidate on"
        return #" \quad \text{\#(label) }[\#(a), \#(b)]"#
    }
}

/// A process-local barrier used by offscreen scenarios, tests and the performance harness.
final class FlintHold: @unchecked Sendable {
    let handle: OpaquePointer
    init(_ slots: Int32) { handle = qalc_flint_hold_create(slots)! }
    deinit {
        release()
        qalc_flint_hold_destroy(handle)
    }

    func release() { qalc_flint_hold_release(handle) }
    var matrixPowerMultiplications: UInt64 { qalc_flint_hold_matrix_power_multiplications(handle) }

    func seedBothSlots() -> [Task<Answer, Never>] {
        (0..<2).map { _ in
            Task { await Engine().evaluate("expand((x+1)^8)", preview: true, hold: self) }
        }
    }

    #if DEBUG
    func expire() { qalc_flint_hold_expire(handle) }
    #endif

    func reached(finished: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: qalc_flint_hold_wait(self.handle, finished ? 1 : 0) != 0)
            }
        }
    }
}

struct NativeResultMetadata: Decodable, Sendable {
    var certifiableContinuedFraction: Bool?
    var antiderivativePolynomial: Bool?
    var sameClosedSumForms: Bool?
    var certifiedSpectrum: Bool?
    var exactErf: Bool?
    var estimatedError: String?
    struct RewriteOffers: OptionSet, Decodable, Sendable {
        let rawValue: Int
        static let trig = Self(rawValue: 1)
        static let topTrig = Self(rawValue: 2)
        static let power = Self(rawValue: 4)
        static let logs = Self(rawValue: 8)
        static let condensed = Self(rawValue: 16)
        static let topLog = Self(rawValue: 32)
        static let denested = Self(rawValue: 64)
        static let alreadyDenested = Self(rawValue: 128)

        var hasViews: Bool { !intersection([.trig, .power, .logs, .condensed]).isEmpty }
    }

    let kind: ResultKind
    let retainedFidelity: Fidelity
    let displayFidelity: Fidelity
    let normalTail: String?
    let distribution: Bool?
    let coverage: Coverage.Kind?
    let searchLower: String?
    let searchUpper: String?
    let bracketedSolve: Bool?
    let bracketLowerTree: String?
    let bracketUpperTree: String?
    let retainedRootErrorBound: String?
    let complexRetry: Bool?
    let periodParameter: String?
    var solveAlternatives: [String]?
    var conditions: [Condition]
    struct Offers: Decodable, Sendable {
        let integer, hasUnits, isReal, canFactor, hasDistinctDecimal, isAlgebra: Bool
        let derivedInteger: Bool?
        let algebraForms: [FormID]
        let algebraForm: FormID?
        let equivalentAlgebra, deferredAlgebra: Int
        let roman, mixed, rectangular, phaseEligible: Bool
        let binaryFraction, octalFraction, hexFraction: Bool?
        let vertex, horner, collected, sameVertex, sameHorner, sameCollected: Bool?
        let dms, dmsEquivalent: Bool?
        let mixedFamily: MixedUnits?
        let rewrites: RewriteOffers?
        var condensedRequirement, expandedLogsRequirement: String?

        func offersRadixFraction(_ form: FormID) -> Bool {
            switch form {
            case .binary: binaryFraction == true
            case .octal: octalFraction == true
            case .hex: hexFraction == true
            default: false
            }
        }
    }
    var offers: Offers
    let decimalDigits: Int
    let measurementDecimal: Bool
    let statistics: Bool?
    let pairedScalar: Bool?
    let pairedGeometry: Bool?
    let conversion: Bool
    let authoredConstant: Bool
    let authoredUncertainty: Bool
    let roundDecimal: Bool
    let roundedToZero: Bool
    let note: String?
    let matrixForm: String?
    let measurement: MeasurementEstimate?
    let affineSystem: Bool?
    let characteristicPolynomial: Bool?
    let collectVariable: String?
    let integerForm: FormID?
    let bezoutOperands: [String]?
}

/// The old engine output flags exist only at the bridge boundary.
private struct LegacyFlags {
    let approximate, integer, error, stopped, units, real, factored, distinctDecimal, resumable, polynomial: Bool
    let algebraForms: [AnswerForm]
    let algebraForm: AnswerForm?
    var equivalentAlgebra = 0, deferredAlgebra = 0
    var roman = false

    static func decode(_ bits: Int32) -> Self {
        let forms = AnswerForm.allCases.filter {
            $0.isLegacyPolynomial && bits & (1 << ($0.rawValue - AnswerForm.combined.rawValue + 10)) != 0
        }
        return Self(approximate: bits & 1 != 0, integer: bits & 2 != 0, error: bits & 4 != 0,
                    stopped: bits & 8 != 0, units: bits & 16 != 0, real: bits & 32 != 0,
                    factored: bits & 64 != 0, distinctDecimal: bits & 128 != 0,
                    resumable: bits & 256 != 0, polynomial: bits & 512 != 0,
                    algebraForms: forms, algebraForm: forms.first { $0.rawValue - 8 == Int((bits >> 15) & 7) },
                    equivalentAlgebra: Int((bits >> 18) & 31), deferredAlgebra: Int((bits >> 23) & 31),
                    roman: bits & (1 << 28) != 0)
    }
}

/// Retains the calculator's exact result independently of the displayed form.
final class EngineValue: @unchecked Sendable {
    private static let liveValues = DispatchGroup()

    let handle: OpaquePointer?
    let temporal: TemporalValue?
    let symbols: [String: String]
    let snapshot: String?
    let isMatrix: Bool
    init(_ handle: OpaquePointer, symbols: [String: String] = [:], snapshot: String? = nil, isMatrix: Bool = false) {
        self.handle = handle
        self.temporal = nil
        self.symbols = symbols
        self.snapshot = snapshot
        self.isMatrix = isMatrix
        Self.liveValues.enter()
    }
    init(_ temporal: TemporalValue) {
        handle = nil
        self.temporal = temporal
        symbols = [:]
        snapshot = TemporalValue.snapshotPrefix + temporal.source
        isMatrix = false
    }

    deinit {
        guard let handle else { return }
        let address = UInt(bitPattern: handle)
        Engine.queue.async {
            qalc_calculator_enter(1)
            qalc_value_destroy(OpaquePointer(bitPattern: address))
            qalc_calculator_leave()
            Self.liveValues.leave()
        }
    }

    /// Once the CLI has released its results, drain value destruction and native work.
    static func waitForCleanup() async {
        await withCheckedContinuation { continuation in
            liveValues.notify(queue: Engine.queue) {
                Engine.queue.async(flags: .barrier) { continuation.resume() }
            }
        }
    }
}

/// Debug observation and fault injection for a single integer factor request.
final class FactorWorkerProbe: @unchecked Sendable {
    let handle: OpaquePointer

    init(executable: String = "", fault: Int = QALC_FACTOR_HOLD, stage: UInt32 = 0) {
        handle = qalc_factor_probe_create(executable, UInt32(fault), stage)!
    }

    deinit { qalc_factor_probe_destroy(handle) }

    var pid: pid_t { qalc_factor_probe_pid(handle) }
    var entered: Bool { qalc_factor_probe_entered(handle) != 0 }
    var reaped: Bool { pid > 0 && kill(pid, 0) == -1 && errno == ESRCH }
    func expire() { qalc_factor_probe_expire(handle) }
}

/// Calculator access is serialized by CQalc. Native-only waits release its lane.
final class Engine: Sendable {
    fileprivate static let queue = DispatchQueue(label: "sangi.engine", qos: .userInitiated, attributes: .concurrent)

    static let signposts = OSSignposter(subsystem: "Sangi", category: "Evaluation")

    enum NativeOperation: Sendable { case evaluate, format }

    private let observeNative: (@Sendable (NativeOperation) -> Void)?
    private let clock: @Sendable () -> Date
    private let factorWorkerProbe: FactorWorkerProbe?

    init(clock: @escaping @Sendable () -> Date = { Date() }, observeNative: (@Sendable (NativeOperation) -> Void)? = nil,
         factorWorkerProbe: FactorWorkerProbe? = nil) {
        self.clock = clock
        self.observeNative = observeNative
        self.factorWorkerProbe = factorWorkerProbe
    }

    /// Evaluates exactly, then shows the result in `form` (exact, decimal, hex, binary or factors).
    func evaluate(_ expression: String, form: AnswerForm = .exact, unitPreview: Bool = false,
                  bindings: [String: EngineValue] = [:], captureValue: Bool = false, previewAssignment: Bool = false,
                  diagnosticInput: String? = nil, canonical: Bool = false, resuming: EngineValue? = nil,
                  formatting: EngineValue? = nil, math: MathOptions = MathOptions(), preview: Bool = false,
                  hold: FlintHold? = nil, allowPartialTargets: Bool = false) async -> Answer {
        // Resolve these typed quantity views from the retained source even when
        // called by the legacy evaluator or forced-form golden harness.
        let quantityForm = form == .dms || form == .mixedUnits
        let request = quantityForm ? EvaluationInput(expression, request: FormRequest(form.id), math: math) : nil
        let answer = await run(expression, form: quantityForm || form.isIntegerView || form == .binaryWidth ? .exact : form, unitPreview: unitPreview,
                               bindings: bindings, captureValue: captureValue || form.isIntegerView,
                               previewAssignment: previewAssignment, diagnosticInput: diagnosticInput,
                               canonical: canonical || form.isIntegerView, resuming: resuming, formatting: formatting,
                               math: math, typed: request, preview: preview, hold: hold, allowPartialTargets: allowPartialTargets)
        if !canonical, !unitPreview, !answer.formConflict, let value = answer.value,
           let requested = quantityForm ? form : answer.authoredForm, requested == .dms || requested == .mixedUnits {
            return await format(answer.mixedUnitsRequest ?? FormRequest(requested.id), value: value, math: math)
        }
        if !canonical, !unitPreview, let word = answer.machineWord, let value = answer.value,
           form == .exact || form == .binaryWidth {
            var shown = await format(FormRequest(.binaryWidth, parameter: .machineWord(word)), value: value, math: math)
            if !shown.text.isEmpty, !shown.isError, !shown.stopped {
                shown.value = value
                shown.references = answer.references
            }
            return shown
        }
        if !canonical, !unitPreview, let value = answer.value,
           let requested = form.id.isComplexView || form.id.isNamedRewrite ? form : answer.authoredForm,
           requested.id.isComplexView || requested.isRewrite && !answer.isPolynomial {
            let shown = await format(FormRequest(requested.id), value: value, math: math)
            if !shown.text.isEmpty || shown.stopped { return shown }
            var fallback = answer
            fallback.message = Resolver.unavailable(requested.id, source: answer, language: .python)
            return fallback
        }
        return form.isIntegerView ? answer.displayingIntegerForm(form) ?? answer : answer
    }

    func evaluate(_ input: EvaluationInput) async -> Resolution {
        await Resolver(engine: self).evaluate(input)
    }

    func evaluateRetaining(_ input: EvaluationInput, preview: Bool = false) async -> Answer {
        await run(input.source, captureValue: true, canonical: true, math: input.math, typed: input, preview: preview)
    }

    func evaluateLegacyCLI(_ source: String) async -> Answer {
        let math = MathOptions()
        let answer = await run(source, math: math, legacyDefaults: true)
        if let value = answer.value, let temporal = value.temporal {
            let form = answer.formConflict ? nil : answer.authoredForm
            let selected = form.map { Resolver.requestedForm($0.id, for: answer) }
                .flatMap { AnswerForm(idOrLegacyAlias: $0.rawValue) } ?? temporal.forms[0]
            var shown = Self.temporalAnswer(value, form: selected)
            shown.note = answer.note
            return shown
        }
        if let word = answer.machineWord, let value = answer.value {
            return await format(FormRequest(.binaryWidth, parameter: .machineWord(word)), value: value, math: math)
        }
        if let form = answer.authoredForm ?? answer.integerForms.first,
           let shown = answer.displayingIntegerForm(form) { return shown }
        if answer.authoredForm == .factors, !answer.isFactored, let value = answer.value {
            return await format(FormRequest(.factored), value: value, math: math)
        }
        if (answer.isAffineSystem || answer.isCharacteristicPolynomial || answer.isRealSet || answer.kind == .lineFit ||
            answer.native?.kind == .closedSum || answer.native?.kind == .series),
           answer.authoredForm == .latex, let latex = answer.tree?.latex {
            var shown = answer
            shown.text = latex
            return shown
        }
        let explicit = answer.mixedUnitsRequest ?? answer.precision.map { FormRequest(.decimal, parameter: $0) } ??
            answer.authoredForm.flatMap {
                $0.isNumberView || $0 == .dms || $0 == .mixedUnits || $0.id.isComplexView || $0.isRewrite && !answer.isPolynomial || $0 == .augmentedRREF && answer.isAffineSystem ||
                    $0 == .coefficients && (answer.isCharacteristicPolynomial || answer.kind == .lineFit) ||
                    $0 == .inequality && answer.isRealSet ? FormRequest($0.id) : nil
            }
        guard !answer.isError, !answer.stopped, let value = answer.value,
              let request = explicit ?? Resolver.defaultSelection(for: answer).formatRequest else { return answer }
        let shown = await formatAutomatic(request, value: value, math: math)
        guard !shown.isError, !shown.stopped, !shown.text.isEmpty else { return answer }
        var result = shown
        result.text = Resolver.displayText(shown)
        return result
    }

    func restore(_ payload: ResultClipboard.Payload, preview: Bool = false) async -> EngineValue? {
        guard !Task.isCancelled else { return nil }
        if payload.value.hasPrefix(TemporalValue.snapshotPrefix) {
            let source = String(payload.value.dropFirst(TemporalValue.snapshotPrefix.count))
            guard source.utf8.count <= 128, payload.fidelity == .exact, payload.conditions.isEmpty,
                  let reading = Reading.timeReading(source, bindings: [:], explicit: nil),
                  case .expression(let body, let dateContext, let durationContext) = reading.outcome else { return nil }
            var parser = TimeExpression(body, clock: { Date(timeIntervalSince1970: 0) }, bindings: [:])
            guard let parsed = try? parser.parse(dateContext: dateContext, durationContext: durationContext) else { return nil }
            let temporal = parsed.withUnit(reading.unit)
            guard temporal.source == source else { return nil }
            return EngineValue(temporal)
        }
        let request = Request()
        qalc_request_preview(request.handle, preview ? 1 : 0)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    guard qalc_request_enter(request.handle) != 0 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    defer { qalc_calculator_leave() }
                    for condition in payload.conditions { Self.addGuard(condition, to: request) }
                    let value = qalc_value_restore(payload.value, request.handle).map {
                        EngineValue($0, snapshot: payload.value)
                    }
                    continuation.resume(returning: value)
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
    }

    func replay(_ payload: ResultClipboard.Payload, form: AnswerForm = .exact,
                math: MathOptions = MathOptions()) async -> Answer? {
        guard let restored = await restore(payload) else { return nil }
        var options = math
        options.degrees = payload.interpretation.degrees
        options.caretIsXOR = payload.interpretation.caretIsXOR
        let parameter = form == .binaryWidth ? payload.machineWord.map(FormRequest.Parameter.machineWord) : nil
        var answer = await run("", captureValue: true, canonical: form == .exact,
                               formatting: restored, math: options, formatRequest: FormRequest(form.id, parameter: parameter))
        answer.value = restored
        answer.retainedFidelity = payload.fidelity
        if let base = payload.radix { answer.baseTitle = "Base \(base)" }
        if payload.form == .dms { answer.typed = .dms }
        if payload.form == .mixedUnits { answer.typed = .mixedUnits }
        answer.mixedUnits = payload.mixedUnits
        answer.machineWord = payload.machineWord
        answer.verifiedMachineWord = payload.machineWord != nil
        if let range = payload.interpretation.searchRange, case .solutions(_, _, let roots, _) = answer.tree {
            answer.note = "\(roots.count) candidate" + (roots.count == 1 ? "" : "s") + " in " + range
        }
        return answer
    }

    func format(_ form: FormRequest, value: EngineValue, math: MathOptions,
                resuming: EngineValue? = nil, hold: FlintHold? = nil) async -> Answer {
        guard form.parameter?.precisionLabel == nil || form.parameter?.isValidPrecision == true else {
            return Answer(text: "", message: "Invalid precision setting", nativeStatus: QALC_STATUS_UNSUPPORTED)
        }
        return await run("", resuming: resuming, formatting: value, math: math, formatRequest: form, hold: hold)
    }

    func formatAutomatic(_ request: FormRequest, value: EngineValue, math: MathOptions) async -> Answer {
        var answer = await format(request, value: value, math: math)
        if request.form == .decimal, request.parameter == nil,
           case .number(let number) = answer.tree, let scientific = Resolver.scientificOutsideDecimalRange(number) {
            answer.tree = .number(scientific)
            answer.text = scientific
        }
        return answer
    }

    func previewUnit(_ target: String, of value: EngineValue, math: MathOptions) async -> Answer {
        if let temporal = value.temporal {
            guard case .duration(let duration, _) = temporal, let unit = ElapsedDuration.Unit(word: target[...]),
                  !Task.isCancelled else { return Answer(text: "", isError: true) }
            return Self.temporalAnswer(EngineValue(.duration(duration, unit: unit)), form: .durationUnit)
        }
        return await run("0 to \(Reading.unitWords(target))", unitPreview: true, formatting: value, math: math)
    }

    func previewDuration(of value: EngineValue, math: MathOptions) async -> Answer? {
        let seconds = await previewUnit("s", of: value, math: math)
        guard let duration = Self.elapsed(from: seconds) else { return nil }
        return Self.temporalAnswer(EngineValue(.duration(duration)), form: .duration)
    }

    /// Whether `index` sits directly in a call's parentheses, not a bare group: det(hilbert(20)), not (foo(2)).
    private static func isArgument(_ index: String.Index, of text: String) -> Bool {
        var depth = 0
        for i in text[..<index].indices.reversed() {
            switch text[i] {
            case ")": depth += 1
            case "(" where depth > 0: depth -= 1
            case "(": return text[..<i].last.map { $0.isLetter || $0.isNumber || $0 == "_" } == true
            default: break
            }
        }
        return false
    }

    private static func elapsed(from seconds: Answer) -> ElapsedDuration? {
        guard seconds.isQuantity, !seconds.isError, seconds.retainedFidelity == .exact, seconds.conditions.isEmpty,
              let copy = seconds.tree?.exactCopy(.plain), copy.hasSuffix(" s"),
              let ticks = ElapsedDuration.exactSeconds(copy.dropLast(2)) else { return nil }
        return ElapsedDuration(ticks: ticks)
    }

    enum TargetWord { case unit, other, unknown }

    func targetWord(_ name: String) async -> TargetWord {
        let request = Request()
        qalc_request_preview(request.handle, 1)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    guard qalc_request_enter(request.handle) != 0 else {
                        continuation.resume(returning: .unknown)
                        return
                    }
                    defer { qalc_calculator_leave() }
                    let kind = qalc_value_kind(name)
                    if kind == 1 { continuation.resume(returning: .unit) }
                    else if kind != 0 || qalc_is_function(name) != 0 { continuation.resume(returning: .other) }
                    else { continuation.resume(returning: .unknown) }
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
    }

    private func run(_ expression: String, form: AnswerForm = .exact, unitPreview: Bool = false,
                     bindings: [String: EngineValue] = [:], captureValue: Bool = false, previewAssignment: Bool = false,
                     diagnosticInput: String? = nil, canonical: Bool = false, resuming: EngineValue? = nil,
                     formatting: EngineValue? = nil, math: MathOptions, typed: EvaluationInput? = nil,
                     formatRequest: FormRequest? = nil, preview: Bool = false, hold: FlintHold? = nil,
                     legacyDefaults: Bool = false, allowPartialTargets: Bool = false) async -> Answer {
        guard !Task.isCancelled else { return Answer(text: "", stopped: true) }
        guard expression.utf8.count <= EvaluationInput.maxBytes else {
            return Answer(text: "", isError: true, message: "Input is too large", nativeStatus: QALC_STATUS_SIZE_LIMIT)
        }
        if let formatting, let temporal = formatting.temporal {
            let choice = formatRequest.flatMap { AnswerForm(idOrLegacyAlias: $0.form.rawValue) } ?? form
            return Self.temporalAnswer(formatting, form: choice == .exact ? temporal.forms[0] : choice)
        }
        if formatting == nil, !unitPreview,
           let reading = Reading.timeReading(expression, bindings: bindings,
                                             explicit: typed?.request?.form ?? (form.id.isTemporal ? form.id : nil)),
           let time = await evaluateTime(reading, source: expression, form: form, bindings: bindings,
                                         math: math, canonical: canonical, preview: preview, resuming: resuming,
                                         allowPartialTargets: allowPartialTargets) {
            return time
        }
        let request = Request()
        let isPreview = preview || unitPreview || formatRequest != nil
        qalc_request_preview(request.handle, isPreview ? 1 : 0)
        if let hold { qalc_request_hold(request.handle, hold.handle) }
        #if DEBUG
        if let factorWorkerProbe { qalc_request_factor_probe(request.handle, factorWorkerProbe.handle) }
        #endif
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiting = Self.signposts.beginInterval("Calculator queue", id: Self.signposts.makeSignpostID())
                Self.queue.async {
                    guard qalc_request_enter(request.handle) != 0 else {
                        Self.signposts.endInterval("Calculator queue", waiting)
                        continuation.resume(returning: Answer(text: "", stopped: true))
                        return
                    }
                    var onLane = true
                    defer { if onLane { qalc_calculator_leave() } }
                    Self.signposts.endInterval("Calculator queue", waiting)
                    let executing = Self.signposts.beginInterval("Evaluation", id: Self.signposts.makeSignpostID())
                    defer { Self.signposts.endInterval("Evaluation", executing) }
                    guard qalc_request_cancelled(request.handle) == 0 else {
                        continuation.resume(returning: Answer(text: "", stopped: true))
                        return
                    }
                    if typed != nil, expression.utf8.contains(0) || expression.allSatisfy(\.isWhitespace) {
                        let message = expression.utf8.contains(0) ? "Input contains a null byte" : "Enter an expression"
                        continuation.resume(returning: Answer(text: "", isError: true, message: message))
                        return
                    }
                    let assignment = (previewAssignment || typed != nil) ? Reading.assignmentIntent(in: expression) : nil
                    var source = expression
                    var offset = 0
                    if case let .assign(name, rhs)? = assignment {
                        let message: String? = if name == "ans" {
                            "ans is reserved for the last result"
                        } else if Reading.constants.contains(name.lowercased()) {
                            "\(name) is a math constant"
                        } else if LibraryEntry.byName[name.lowercased()]?.arguments.isEmpty == false {
                            "`\(name)` is a function"
                        } else { nil }
                        if let message {
                            continuation.resume(returning: Answer(text: "", isError: true, message: message,
                                diagnostic: InputDiagnostic.from(message, in: diagnosticInput ?? expression), intent: assignment ?? .evaluate))
                            return
                        }
                        if rhs.allSatisfy(\.isWhitespace) {
                            continuation.resume(returning: Answer(text: "", unfinished: true, intent: assignment ?? .evaluate))
                            return
                        }
                        source = String(rhs)
                        offset = rhs.startIndex.utf16Offset(in: expression)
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
                                }, math: math, variables: Set(bindings.keys),
                                matrixBindings: source.contains("^T") || source.contains("ᵀ")
                                    ? Set(bindings.compactMap { $0.value.isMatrix ? $0.key : nil }) : [],
                                valueKind: { qalc_value_kind($0) },
                                externalForm: typed?.request?.form, allowPartialTargets: allowPartialTargets)
                    }
                    let annotation = formatting == nil ? Reading.conditionAnnotation(in: source) : nil
                    var body = annotation?.expression ?? source
                    if formatting == nil, body.hasPrefix("≈ ") {
                        qalc_request_approximate(request.handle)
                        body.removeFirst(2)
                        offset += 2
                    }
                    let reading = formatting == nil ? read(body) : Reading("", math: math)
                    let intent = assignment ?? reading.intent
                    guard qalc_request_cancelled(request.handle) == 0 else {
                        continuation.resume(returning: Answer(text: "", stopped: true, intent: intent))
                        return
                    }
                    if let issue = reading.diagnostic, issue.isError {
                        continuation.resume(returning: Answer(text: "", isError: true, message: issue.message,
                                                              diagnostic: issue.offset(by: offset), wordSpans: reading.wordSpans.map {
                                                                  Reading.WordSpan(range: NSRange(location: $0.range.location + offset,
                                                                                                  length: $0.range.length), kind: $0.kind)
                                                              }, writtenForm: reading.writtenForm, intent: intent))
                        return
                    }
                    if reading.unfinished {
                        continuation.resume(returning: Answer(text: "", unfinished: true, intent: intent))
                        return
                    }
                    if reading.missingModulus {
                        let message = "mod needs a modulus"
                        continuation.resume(returning: Answer(text: "", isError: true, message: message,
                                                              diagnostic: InputDiagnostic.from(message, in: diagnosticInput ?? expression)))
                        return
                    }
                    let bound = Self.bind(formatting == nil ? reading.expression : source, scopes: reading.scopes,
                                          angles: reading.authoredAngles, values: bindings, request: request,
                                          collectReferences: assignment != nil, bareLetters: canonical || typed != nil)
                    if let measured = reading.measuredConstant {
                        qalc_request_measure(request.handle, measured.id, measured.value, measured.uncertainty)
                    }
                    let boundSource = bound.source
                    var symbols = bound.symbols
                    symbols.merge(formatting?.symbols ?? [:]) { current, _ in current }
                    symbols.merge(resuming?.symbols ?? [:]) { current, _ in current }
                    let localSymbols = symbols.filter { $0.key != $0.value }
                    func restoreSymbols(_ text: String, keepingQuotes: Bool = false) -> String {
                        guard !symbols.isEmpty else { return text }
                        let unquoted = text.replacing(/['"]([\p{L}_][\p{L}\p{Nd}_]*)['"]/) {
                            guard let name = symbols[String($0.1)] else { return String($0.0) }
                            return keepingQuotes ? "'\(name)'" : name
                        }
                        guard !localSymbols.isEmpty else { return unquoted }
                        return unquoted.replacing(/\bSangiScope_+Local_[\p{L}\p{Nd}_]+\b/) {
                            localSymbols[String($0.0)] ?? String($0.0)
                        }
                    }
                    let nativeForm: AnswerForm = if form == .exact, let typed = reading.form, typed.isPolynomial { typed }
                        else if form == .fraction || form.id.isTemporal { .exact }
                        else { form }
                    let options = nativeForm.rawValue | (reading.factor ? 16 : 0) | (reading.expand ? 32 : 0)
                        | (unitPreview ? 64 : 0) | (canonical ? 128 : 0) | (reading.form == .factors ? 256 : 0)
                        | (reading.complex ? 512 : 0)
                        | (!reading.plotLabels.isEmpty ? 1024 : 0)
                        | (reading.factorField ? 2048 : 0)
                        | (reading.implicitDegrees ? 4096 : 0) | (reading.validateXOR ? 8192 : 0)
                        | (reading.intent == .compare ? 32768 : 0)
                        | (reading.rewrite == .simplify ? 65536 : 0)
                        | (reading.rewrite == .rationalize ? 131072 : 0)
                        | (reading.nonRealField ? 262144 : 0)
                    if let resuming { qalc_request_resume(request.handle, resuming.handle) }
                    if let formatting, formatRequest == nil { qalc_request_format(request.handle, formatting.handle) }
                    if let start = reading.percentStart {
                        let denominator = Self.bind(start, scopes: [], values: bindings, request: nil, aliases: bound.aliases)
                        qalc_request_percent_start(request.handle, denominator.source)
                    }
                    if let annotation {
                        for condition in annotation.conditions {
                            Self.addGuard(condition, to: request)
                        }
                    }
                    var metadata: NativeResultMetadata?
                    var conditions: [Condition] = []
                    var nativeStatus: QalcStatusCode?
                    var checkpoint: EngineValue?
                    let text = withExtendedLifetime((bindings, resuming, formatting)) {
                        let plainLegacy = legacyDefaults && intent == .evaluate && reading.form == nil &&
                            !reading.factor && !reading.expand && reading.rewrite == nil
                        let typedComplex = nativeForm.id.isComplexView || reading.writtenForm?.isComplexView == true ||
                            reading.contextualForm == "exponential" || reading.contextualForm == "standard form"
                        let typedNumber = nativeForm.isNumberView || nativeForm == .octal || nativeForm == .roman || nativeForm == .coefficients ||
                            reading.machineWord != nil ||
                            legacyDefaults && (reading.precision != nil || reading.form?.isNumberView == true || reading.form?.isIntegerView == true)
                        let typedQuantity = reading.form == .dms || reading.form == .mixedUnits || reading.measuredConstant != nil
                        let matrixView = legacyDefaults && (reading.form == .coefficients ||
                            reading.form == .latex && boundSource.range(of: "charpoly", options: .caseInsensitive) != nil)
                        let typedCalculus = nativeForm == .series || legacyDefaults && reading.form == .latex &&
                            boundSource.firstMatch(of: /^(?:taylor|series|sum)\s*\(/.ignoresCase()) != nil
                        let typedRewrite = nativeForm.id.isNamedRewrite || reading.writtenForm?.isNamedRewrite == true || reading.writtenForm == .expanded
                        if typed != nil || formatRequest != nil || canonical && formatting == nil || plainLegacy || nativeForm.id.isPolynomialView ||
                            reading.solving && formatting == nil || typedQuantity || typedNumber || typedComplex || typedRewrite || matrixView || typedCalculus || unitPreview && formatting != nil {
                            let requested = !reading.formConflict && !reading.primeAlias ? typed?.request?.form ?? reading.writtenForm : nil
                            let preferred = requested.flatMap { $0.isAlgebra || $0.isNamedRewrite ? $0 : nil }
                            let legacyBase = reading.form == .base && !reading.formConflict && reading.baseTitle != "Octal" &&
                                reading.baseTitle.flatMap { Int($0.dropFirst(5)) } == nil
                            let quantityRequest = requested.flatMap { $0 == .dms || $0 == .mixedUnits ? $0 : nil }
                            let baseForm = reading.measuredConstant != nil ? .exact
                                : quantityRequest ?? preferred ?? (nativeForm.id.isComplexView ? .exact : nativeForm.id)
                            var nativeOptions = Self.nativeOptions(form: formatRequest ?? FormRequest(baseForm),
                                                                   reading: reading, canonical: canonical && !(typed != nil && legacyBase),
                                                                   math: math)
                            var result = QalcEvalResult()
                            defer { qalc_eval_result_clear(&result) }
                            if unitPreview, formatting != nil {
                                nativeOptions.unit_preview = 1
                                self.observeNative?(.format)
                                qalc_evaluate(request.handle, boundSource, &nativeOptions, &result)
                            } else if let formatting {
                                self.observeNative?(.format)
                                if case .nearest(let literal) = formatRequest?.parameter {
                                    literal.withCString {
                                        nativeOptions.parameter.literal = $0
                                        qalc_format(request.handle, formatting.handle, &nativeOptions, &result)
                                    }
                                } else {
                                    qalc_format(request.handle, formatting.handle, &nativeOptions, &result)
                                }
                            } else {
                                self.observeNative?(.evaluate)
                                qalc_evaluate(request.handle, boundSource, &nativeOptions, &result)
                            }
                            if let json = result.metadata_json {
                                metadata = try? JSONDecoder().decode(NativeResultMetadata.self, from: Data(bytes: json, count: strlen(json)))
                            }
                            conditions = metadata?.conditions ?? []
                            digits = Int32(clamping: metadata?.decimalDigits ?? 0)
                            nativeStatus = result.status_code
                            checkpoint = result.checkpoint.map { EngineValue($0, symbols: symbols) }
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
                        self.observeNative?(formatting == nil ? .evaluate : .format)
                        let text = withUnsafeMutablePointer(to: &value) {
                            qalc_eval(request.handle, boundSource, Int32(options), Int32(clamping: math.decimalPlaces),
                                      &flags, &digits, &tree, &message, &note, captureValue ? $0 : nil)
                        }
                        nativeStatus = qalc_request_status(request.handle)
                        if let json = qalc_request_conditions(request.handle) {
                            conditions = (try? JSONDecoder().decode([Condition].self, from: Data(bytes: json, count: strlen(json)))) ?? []
                            free(json)
                        }
                        return text
                    }
                    defer { free(text); free(tree); free(message); free(note) }
                    let engineMessage: String? = message.map { raw -> String in
                        let message = String(cString: raw)
                        // An unknown call inside a matrix function fails the outer argument check first: name the cause.
                        if message == "Expected a rectangular matrix",
                           let call = expression.matches(of: /([\p{L}_][\p{L}\p{Nd}_]*)\s*\(/).first(where: { call in
                               let name = String(call.1)
                               return Engine.isArgument(call.range.lowerBound, of: expression) && qalc_is_function(name) == 0 && bindings[name] == nil && qalc_value_kind(name) == 0
                           }) {
                            return "Unknown name \"\(call.1)\""
                        }
                        if Reading.percentChange(in: expression) != nil {
                            if message.hasPrefix("isn’t a unit at target") { return "Percent change needs compatible units" }
                            if message == "Division by zero" { return "Percent change needs a nonzero starting value" }
                        }
                        let namesByAlias = Dictionary(uniqueKeysWithValues: bound.aliases.map { ($0.value, $0.key) })
                        let restored = restoreSymbols(message)
                        return restored.replacing(/\bSangiScope_+\d+\b/) {
                            namesByAlias[String($0.0)] ?? String($0.0)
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
                            algebraForm: offers.algebraForm.flatMap { AnswerForm(idOrLegacyAlias: $0.rawValue) },
                            equivalentAlgebra: offers.equivalentAlgebra, deferredAlgebra: offers.deferredAlgebra,
                            roman: offers.roman)
                    } else {
                        flagsDecoded = LegacyFlags.decode(flags)
                    }
                    let stopped = flagsDecoded.stopped || nativeStatus == QALC_STATUS_STOPPED || nativeStatus == QALC_STATUS_TIMEOUT
                    let isError = flagsDecoded.error || nativeStatus == QALC_STATUS_ERROR || nativeStatus == QALC_STATUS_SIZE_LIMIT
                    let rangeRepair = reading.diagnostic?.fix?.label == "Use binder clause"
                    var issue = isError && !rangeRepair || rangeRepair && metadata?.kind == .closedSum
                        ? nil : reading.diagnostic?.offset(by: offset)
                    if rangeRepair, let engineMessage { issue?.message = engineMessage }
                    if metadata?.complexRetry == true {
                        issue = Status.complexFix(in: diagnosticInput ?? expression)
                    }
                    if let engineMessage, let delta = InputDiagnostic.deltaTarget(engineMessage, in: diagnosticInput ?? expression) {
                        issue = delta
                    }
                    if engineMessage == "XOR needs whole numbers", math.caretIsXOR {
                        let cuts = Reading.conversions(in: source)
                        let body = source[..<(cuts.first?.lowerBound ?? source.endIndex)]
                        let carets = body.matches(of: Reading.token).filter { $0.0 == "^" }
                        if carets.count <= 12 {
                            var fixes: [Range<String.Index>] = []
                            for caret in carets where qalc_request_cancelled(request.handle) == 0 {
                                var candidate = source
                                candidate.replaceSubrange(caret.range, with: "**")
                                let replacement = read(candidate)
                                guard replacement.diagnostic?.isError != true else { continue }
                                let source = Self.bind(replacement.expression, scopes: replacement.scopes, angles: replacement.authoredAngles,
                                                       values: bindings, request: nil, aliases: bound.aliases).source
                                var check: Int32 = 8
                                free(qalc_eval(request.handle, source, Int32(options) | 16384, 0, &check, nil, nil, nil, nil, nil))
                                if check == 0 { fixes.append(caret.range) }
                            }
                            let targetCarets = source[body.endIndex...].matches(of: Reading.token).filter { $0.0 == "^" }
                            if carets.isEmpty, targetCarets.count == 1, let target = targetCarets.first {
                                var check: Int32 = 8
                                free(qalc_eval(request.handle, boundSource, Int32(options) | 16384, 0, &check, nil, nil, nil, nil, nil))
                                if check == 0 { fixes.append(target.range) }
                            }
                            if fixes.count == 1, let range = fixes.first {
                                issue = InputDiagnostic.issue("XOR needs whole numbers", in: source, on: range,
                                                              replacing: range, with: "**").offset(by: offset)
                            }
                        }
                    }
                    let snapshot: String?
                    if canonical, let value, !flagsDecoded.resumable, qalc_request_cancelled(request.handle) == 0,
                       let encoded = qalc_value_snapshot(value) {
                        snapshot = restoreSymbols(String(cString: encoded))
                        free(encoded)
                    } else { snapshot = nil }
                    // The remaining work uses owned strings and immutable Swift trees.
                    qalc_calculator_leave()
                    onLane = false
                    if let annotation, !isError, nativeStatus == QALC_STATUS_OK || nativeStatus == nil,
                       metadata?.coverage != .provedEmpty {
                        issue = (offset == 0 ? annotation : Reading.conditionAnnotation(in: expression) ?? annotation)
                            .diagnostic(in: expression)
                    }
                    let kind = metadata?.kind ?? (flagsDecoded.integer ? .integer : flagsDecoded.real ? .exactReal : .other)
                    let nativeMixedUnits = reading.contextualForm == "mixed" && [.quantity, .angle].contains(kind)
                    let effectiveForm = nativeMixedUnits ? nil : reading.contextualForm.flatMap {
                        Words.form(for: $0, kind: kind)
                    } ?? reading.writtenForm
                    if reading.primeAlias, !flagsDecoded.integer, !isError {
                        issue = InputDiagnostic(message: "Factored needs a whole number")
                    }
                    if issue == nil, engineMessage == "No supported rewrite found" {
                        issue = InputDiagnostic(message: engineMessage)
                    }
                    // Errors, undefined results and warnings outrank a reading; libqalculate's own note about implicit multiplication is the reading.
                    if issue?.isReading == true {
                        let status = engineMessage.flatMap { $0.hasPrefix("The expression is ambiguous") ? nil
                            : Status.from($0, isError: isError, input: diagnosticInput ?? expression) }
                        if isError || nativeStatus.map({ $0 != QALC_STATUS_OK }) == true || status.map({ $0.kind != "info" }) == true {
                            issue = nil
                        }
                    }
                    let diagnostic = issue?.message ?? engineMessage
                    if !symbols.isEmpty {
                        for index in conditions.indices {
                            let angleGuard = conditions[index].predicate.expression?.hasPrefix("cos(") == true
                            conditions[index].text = restoreSymbols(conditions[index].text, keepingQuotes: angleGuard)
                            if let symbol = conditions[index].predicate.symbol {
                                conditions[index].predicate.symbol = restoreSymbols(symbol)
                            }
                            if let expression = conditions[index].predicate.expression {
                                conditions[index].predicate.expression = restoreSymbols(expression, keepingQuotes: angleGuard)
                            }
                        }
                        metadata?.conditions = conditions
                        let alternatives = metadata?.solveAlternatives?.map { restoreSymbols($0) }
                        metadata?.solveAlternatives = alternatives
                        if var offers = metadata?.offers {
                            offers.condensedRequirement = offers.condensedRequirement.map { restoreSymbols($0) }
                            offers.expandedLogsRequirement = offers.expandedLogsRequirement.map { restoreSymbols($0) }
                            metadata?.offers = offers
                        }
                    }
                    var node = tree.flatMap {
                        let json = String(cString: $0)
                        return MathNode(json: localSymbols.isEmpty ? json : json.replacing(/"([\p{L}_][\p{L}\p{Nd}_]*)"/) {
                            localSymbols[String($0.1)].map { "\"\($0)\"" } ?? String($0.0)
                        })
                    }
                    if case .plot(var curves) = node {
                        for i in curves.indices {
                            if let index = Int(curves[i].label), reading.plotLabels.indices.contains(index) {
                                curves[i].label = reading.plotLabels[index]
                            }
                        }
                        node = .plot(curves)
                    }
                    let undefinedComparison = intent == .compare && nativeStatus == QALC_STATUS_UNDEFINED
                    let answerText = undefinedComparison ? "undefined" : text.map { restoreSymbols(String(cString: $0)) } ?? ""
                    let rewrites = metadata?.offers.rewrites
                    let typed = if effectiveForm == .expanded,
                                   rewrites?.intersection([.topLog, .topTrig]).isEmpty == false {
                        AnswerForm.expanded
                    } else if reading.form?.id.isPolynomialView == true {
                        reading.form
                    } else if flagsDecoded.polynomial, metadata?.characteristicPolynomial != true,
                              reading.factor || reading.expand || reading.rewrite == .simplify || reading.form?.isPolynomial == true {
                        flagsDecoded.algebraForm
                    } else {
                        reading.form ?? (canonical && reading.factor && flagsDecoded.integer ? .factors : nil)
                    }
                    let authored: AnswerForm? = if reading.primeAlias {
                        flagsDecoded.integer ? .factors : nil
                    } else if reading.contextualForm != nil, let effectiveForm {
                        AnswerForm(idOrLegacyAlias: effectiveForm.rawValue)
                    } else { typed }
                    var spans = reading.wordSpans.map {
                        Reading.WordSpan(range: NSRange(location: $0.range.location + offset, length: $0.range.length), kind: $0.kind)
                    }
                    if case .assign(let name, _) = intent, let range = expression.range(of: name), range.upperBound.utf16Offset(in: expression) <= offset {
                        spans.append(Reading.WordSpan(range: NSRange(range, in: expression), kind: .symbol))
                    }
                    let resultNote = (metadata?.note ?? note.map { String(cString: $0) } ?? reading.infoNote).map { restoreSymbols($0) }
                    let fidelity: Fidelity = metadata?.retainedFidelity ?? (resultNote?.hasPrefix("estimated error < ") == true
                        ? .estimate : flagsDecoded.approximate ? .rounded : .exact)
                    var codeViews: [CodeLanguage: String] = [:]
                    if (canonical || formatRequest != nil), !isError, !stopped, !flagsDecoded.units,
                       !flagsDecoded.integer || typed == .code, !reading.solving,
                       !flagsDecoded.polynomial || !conditions.isEmpty, let node {
                        for language in CodeLanguage.allCases where qalc_request_cancelled(request.handle) == 0 {
                            codeViews[language] = node.code(language)
                        }
                    }
                    continuation.resume(returning: Answer(text: answerText,
                                                          approximate: flagsDecoded.approximate, isInteger: flagsDecoded.integer,
                                                          isError: isError && !undefinedComparison, stopped: stopped,
                                                          message: diagnostic,
                                                          tree: node,
                                                          typed: authored, codeLanguage: reading.codeLanguage, decimalDigitCount: Int(digits),
                                                          value: value.map { EngineValue($0, symbols: symbols, snapshot: snapshot,
                                                                                           isMatrix: metadata?.kind == .matrix) },
                                                          logReading: reading.logReading, references: bound.references,
                                                          diagnostic: issue ?? diagnostic.flatMap { InputDiagnostic.from($0, in: diagnosticInput ?? expression) },
                                                          baseTitle: reading.baseTitle, isQuantity: flagsDecoded.units,
                                                          isReal: flagsDecoded.real, isFactored: flagsDecoded.factored,
                                                          isSolve: reading.solving || kind == .solutions, note: resultNote,
                                                          resumable: flagsDecoded.resumable, hasDecimal: flagsDecoded.distinctDecimal,
                                                          isPolynomial: flagsDecoded.polynomial, polynomialForms: flagsDecoded.algebraForms,
                                                          polynomialForm: metadata?.characteristicPolynomial == true ? .expanded : flagsDecoded.algebraForm,
                                                          retainedFidelity: fidelity,
                                                          conditions: conditions, native: metadata, nativeStatus: nativeStatus,
                                                          wordSpans: spans, draftTarget: reading.draftTarget, writtenForm: effectiveForm,
                                                          mixedUnits: reading.mixedUnits, machineWord: reading.machineWord,
                                                          precision: reading.precision, formConflict: reading.formConflict,
                                                          checkpoint: checkpoint, intent: intent, codeViews: codeViews,
                                                          equivalentAlgebra: flagsDecoded.equivalentAlgebra,
                                                          deferredAlgebra: flagsDecoded.deferredAlgebra, supportsRoman: flagsDecoded.roman,
                                                          scalarNotation: reading.scalarNotation,
                                                          isDefiniteCalculus: reading.isDefiniteCalculus || metadata?.exactErf == true ||
                                                              metadata?.estimatedError != nil))
                }
            }
        } onCancel: {
            qalc_cancel(request.handle)
        }
        return Task.isCancelled ? Answer(text: "", stopped: true) : answer
    }

    private static func temporalAnswer(_ value: EngineValue, form: AnswerForm) -> Answer {
        let temporal = value.temporal!
        if temporal.kind == .calendarDays, form.isCode {
            let view = temporal.render(.exact)
            let text = form == .latex ? view.tree.latex : temporal.codeViews[.python]!
            return Answer(text: text, value: value)
        }
        guard temporal.forms.contains(form) || form == .offset && temporal.forms.contains(.utc) else {
            return Answer(text: "", message: "\(form.title) does not apply to this answer", nativeStatus: QALC_STATUS_UNSUPPORTED)
        }
        let view = temporal.render(form)
        return Answer(text: view.text, tree: view.tree, value: value, codeViews: temporal.codeViews)
    }

    private func evaluateTime(_ reading: TimeReading, source: String, form: AnswerForm,
                              bindings: [String: EngineValue], math: MathOptions, canonical: Bool, preview: Bool,
                              resuming: EngineValue?, allowPartialTargets: Bool) async -> Answer? {
        func invalid(_ message: String) -> Answer {
            Answer(text: "", isError: true, message: message, diagnostic: reading.issue ?? .issue(message, in: source), intent: reading.intent)
        }
        let body: Substring
        let dateContext: Bool
        let durationContext: Bool
        let draft: Bool
        switch reading.outcome {
        case .expression(let text, let date, let duration):
            (body, dateContext, durationContext, draft) = (text, date, duration, false)
        case .draft(let text, let date, let duration):
            guard allowPartialTargets else { return invalid("Choose a unit or form after the connector") }
            (body, dateContext, durationContext, draft) = (text, date, duration, true)
        case .invalid(let message): return invalid(message)
        case .sizeLimit:
            return Answer(text: "", isError: true, message: "Date or time expression is too large", nativeStatus: QALC_STATUS_SIZE_LIMIT)
        }

        // Preserve the calculator's scalar date accessors and comparisons by
        // projecting validated dates into integers before native evaluation.
        if let projected = try? civilScalar(body, bindings: bindings) {
            var expression = source
            expression.replaceSubrange(body.indicesRange, with: projected.source)
            var answer = await run(expression, form: form, bindings: bindings, captureValue: true,
                                   previewAssignment: reading.intent.id == "assign", canonical: canonical, math: math, preview: preview)
            answer.references.formUnion(projected.references)
            answer.note = projected.note ?? answer.note
            answer.wordSpans = reading.spans
            return answer
        }

        var parser = TimeExpression(body, clock: clock, bindings: bindings)
        let parsed: TemporalValue
        var references: Set<String>
        do {
            parsed = try parser.parse(dateContext: dateContext, durationContext: durationContext)
            references = parser.references
        } catch {
            if let constructor = body.wholeMatch(of: /date\s*\((.+)\)/.ignoresCase()) {
                let parts = Reading.split(constructor.1, on: ",").map(Reading.trimmed)
                if parts.count == 3, parts.contains(where: { $0.wholeMatch(of: /[0-9]+/) == nil }),
                   parts.allSatisfy({ $0.wholeMatch(of: #/[0-9+−*/(). -]{1,64}/#) != nil && !$0.contains("**") }) {
                    var numbers: [Int] = []
                    var dependencies: Set<String> = []
                    for part in parts {
                        let value = await run(String(part), bindings: bindings, canonical: true, math: math, preview: preview)
                        if Task.isCancelled || value.stopped || value.isBusy { return value }
                        guard value.isInteger, !value.isError, value.retainedFidelity == .exact, value.conditions.isEmpty,
                              let integer = Int(value.text.replacingOccurrences(of: "−", with: "-")) else {
                            return invalid("Date needs whole numbers for year, month and day")
                        }
                        numbers.append(integer)
                        dependencies.formUnion(value.references)
                    }
                    guard let date = CivilDate(year: numbers[0], month: numbers[1], day: numbers[2]) else {
                        return invalid("Invalid Gregorian date")
                    }
                    return presentTime(.date(date), reading: reading, source: source, form: form, canonical: canonical,
                                       draft: draft, references: dependencies)
                }
            }
            if TimeExpression.nativeNestedDates(body, bindings: bindings) { return nil }
            guard durationContext, !reading.marked else {
                return invalid((error as? TimeExpression.Failure)?.message ?? "Invalid date or time")
            }
            // Use the established exact unit path for e.g. (1/8) min or a
            // stored quantity. A non-time operand keeps its original answer.
            let seconds = await run("(\(body)) to s", bindings: bindings, canonical: true, resuming: resuming, math: math, preview: preview)
            if Task.isCancelled || seconds.stopped || seconds.isBusy { return seconds }
            guard seconds.isQuantity, !seconds.isError, seconds.retainedFidelity == .exact, seconds.conditions.isEmpty,
                  let copy = seconds.tree?.exactCopy(.plain), copy.hasSuffix(" s") else {
                if seconds.isQuantity && !seconds.isError {
                    return invalid("Duration needs an unconditional, exact amount of elapsed time")
                }
                return nil
            }
            guard let duration = Self.elapsed(from: seconds) else {
                return invalid("Duration needs an exact number of seconds with up to nine decimal places")
            }
            parsed = .duration(duration)
            references = seconds.references
        }
        guard !Task.isCancelled else { return Answer(text: "", stopped: true) }
        return presentTime(parsed, reading: reading, source: source, form: form, canonical: canonical,
                           draft: draft, references: references, note: parser.note)
    }

    private func presentTime(_ parsed: TemporalValue, reading: TimeReading, source: String, form: AnswerForm,
                             canonical: Bool, draft: Bool, references: Set<String>, note: String? = nil) -> Answer {
        let calendarForm: AnswerForm? = if parsed.kind == .calendarDays {
            switch reading.unit {
            case .h: .calendarHours
            case .day: .exact
            default: nil
            }
        } else { nil }
        if reading.unit != nil, parsed.kind != .duration, calendarForm == nil {
            let message = "A time unit needs an elapsed duration"
            return Answer(text: "", isError: true, message: message, diagnostic: .issue(message, in: source), intent: reading.intent)
        }
        let temporal = parsed.withUnit(reading.unit)
        let value = EngineValue(temporal)
        let authored = reading.conflict == nil ? reading.written.flatMap { AnswerForm(idOrLegacyAlias: $0.rawValue) }
            ?? calendarForm ?? (reading.unit == nil ? nil : .durationUnit) : nil
        let requested = form == .exact ? authored : form
        let selected = !canonical ? requested.flatMap { temporal.forms.contains($0) ? $0 : nil } : nil
        var answer = Self.temporalAnswer(value, form: selected ?? temporal.forms[0])
        answer.typed = authored
        answer.writtenForm = authored?.id
        answer.wordSpans = reading.spans
        answer.draftTarget = draft
        answer.intent = reading.intent
        answer.references = references
        answer.formConflict = reading.conflict != nil
        answer.precision = reading.precision
        answer.diagnostic = reading.conflict ?? reading.issue
        answer.message = answer.diagnostic?.message
        answer.note = note
        if case .assign(let name, _) = reading.intent {
            let message = if name == "ans" { "ans is reserved for the last result" }
                else if Reading.constants.contains(name.lowercased()) { "\(name) is a math constant" }
                else if LibraryEntry.byName[name.lowercased()]?.arguments.isEmpty == false {
                    "\(name) is reserved"
                } else { nil as String? }
            if let message {
                return Answer(text: "", isError: true, message: message, diagnostic: .issue(message, in: source), intent: reading.intent)
            }
            answer.note = [note, "↩ sets " + name].compactMap { $0 }.joined(separator: " · ")
        }
        return answer
    }

    private func civilScalar(_ body: Substring, bindings: [String: EngineValue]) throws
        -> (source: String, references: Set<String>, note: String?)? {
        func date(_ text: Substring, clock: @escaping @Sendable () -> Date) throws -> (CivilDate, Set<String>, String?)? {
            var parser = TimeExpression(Reading.trimmed(text), clock: clock, bindings: bindings)
            guard case .date(let date) = try parser.parse(dateContext: true, durationContext: false) else { return nil }
            return (date, parser.references, parser.note)
        }
        if body.firstMatch(of: /(?:year|month|day|weekday)\s*\(/.ignoresCase()) != nil {
            var stack: [(name: Substring, open: Range<String.Index>, start: String.Index)] = []
            var previous: Regex<Substring>.Match?
            var edits: [(Range<String.Index>, String)] = []
            var references: Set<String> = []
            var note: String?
            let now = clock()
            for token in body.matches(of: Reading.token) where !token.0.allSatisfy(\.isWhitespace) {
                if token.0 == "(" {
                    stack.append((previous?.0 ?? "", token.range, previous?.range.lowerBound ?? token.range.lowerBound))
                } else if token.0 == ")", let call = stack.popLast(),
                          let component = call.name.wholeMatch(of: /(?:year|month|day|weekday)/.ignoresCase()),
                          let (date, names, observed) = try? date(body[call.open.upperBound..<token.range.lowerBound], clock: { now }) {
                    let part = switch component.0.lowercased() {
                    case "year": date.components.year
                    case "month": date.components.month
                    case "day": date.components.day
                    default: date.weekdayNumber
                    }
                    edits.append((call.start..<token.range.upperBound, "(\(part))"))
                    references.formUnion(names)
                    note = observed ?? note
                }
                previous = token
            }
            if !edits.isEmpty {
                var source = body
                for (range, part) in edits.reversed() { source.replaceSubrange(range, with: part) }
                return (String(source), references, note)
            }
        }
        if let relation = body.wholeMatch(of: /(.+?)\s*(==|!=|<=|>=|≤|≥|<|>|=)\s*(.+)/) {
            let now = clock()
            if let (left, leftReferences, leftNote) = try date(relation.1, clock: { now }),
               let (right, rightReferences, rightNote) = try date(relation.3, clock: { now }) {
                return ("\(left.day) \(relation.2) \(right.day)", leftReferences.union(rightReferences), leftNote ?? rightNote)
            }
        }
        return nil
    }

    private static func addGuard(_ condition: Condition, to request: Request) {
        guard let divisor = condition.predicate.divisor else { return }
        // A visible compound condition names the symbols in the retained answer.
        // Read ambiguous names such as c in a determinant in that context again.
        let source = if condition.showExplicitly == true && condition.predicate.kind == .nonzero {
            Self.bind(divisor, scopes: [ScopeRegion(range: divisor.startIndex..<divisor.endIndex,
                                                   binder: nil, kind: .freeParameter)], values: [:], request: nil).source
        } else { divisor }
        qalc_request_add_guard(request.handle, source, condition.text, condition.predicate.symbol ?? "", condition.predicate.value ?? "",
                               condition.showExplicitly == true ? 1 : 0)
    }

    private static func nativeOptions(form: FormRequest, reading: Reading, canonical: Bool, math: MathOptions) -> QalcEvalOptions {
        var options = QalcEvalOptions()
        options.form_id = form.form.nativeID
        options.degrees = reading.implicitDegrees ? 1 : 0
        options.max_decimals = Int32(clamping: math.decimalPlaces)
        if case .places(let count) = form.parameter {
            options.parameter = QalcFormParameter(kind: QALC_PARAMETER_PLACES, value: Int32(clamping: count), literal: nil)
        } else if case .significantFigures(let count) = form.parameter {
            options.parameter = QalcFormParameter(kind: QALC_PARAMETER_SIGNIFICANT_FIGURES, value: Int32(clamping: count), literal: nil)
        } else if case .nearest = form.parameter {
            options.parameter.kind = QALC_PARAMETER_NEAREST
        } else if case .exactDecimal = form.parameter {
            options.parameter.kind = QALC_PARAMETER_EXACT_DECIMAL
        } else if case .base(let base) = form.parameter {
            options.parameter = QalcFormParameter(kind: QALC_PARAMETER_BASE, value: Int32(clamping: base), literal: nil)
        } else if case .mixedUnits(let units) = form.parameter {
            options.parameter = QalcFormParameter(kind: QALC_PARAMETER_MIXED_UNITS, value: Int32(units.rawValue), literal: nil)
        } else if case .machineWord(let word) = form.parameter {
            options.parameter = QalcFormParameter(kind: word.isSigned ? QALC_PARAMETER_SIGNED_WIDTH : QALC_PARAMETER_UNSIGNED_WIDTH,
                                                  value: Int32(clamping: word.width), literal: nil)
        } else if form.form == .collected, let variable = reading.collectVariable?.utf8.first {
            options.parameter = QalcFormParameter(kind: QALC_PARAMETER_POLYNOMIAL_VARIABLE, value: Int32(variable), literal: nil)
        }
        if reading.factor { options.mode |= QALC_MODE_FACTOR.rawValue }
        if reading.expand { options.mode |= QALC_MODE_EXPAND.rawValue }
        if reading.rewrite == .simplify { options.mode |= QALC_MODE_SIMPLIFY.rawValue }
        if reading.rewrite == .rationalize { options.mode |= QALC_MODE_RATIONALIZE.rawValue }
        if canonical { options.mode |= QALC_MODE_CANONICAL.rawValue }
        if reading.form == .factors { options.mode |= QALC_MODE_TYPED_FACTORS.rawValue }
        if reading.complex { options.mode |= QALC_MODE_COMPLEX_ROOTS.rawValue }
        if !reading.plotLabels.isEmpty { options.mode |= QALC_MODE_PLOT.rawValue }
        if reading.factorField { options.mode |= QALC_MODE_FACTOR_FIELD.rawValue }
        if reading.nonRealField { options.mode |= QALC_MODE_NONREAL_FIELD.rawValue }
        if reading.validateXOR { options.mode |= QALC_MODE_VALIDATE_XOR.rawValue }
        if reading.intent == .compare { options.mode |= QALC_MODE_COMPARE.rawValue }
        return options
    }

    private struct BoundSource {
        var source: String
        var aliases: [String: String]
        var symbols: [String: String] = [:]
        var references: Set<String> = []
    }

    private static func bind(_ expression: String, scopes: [ScopeRegion], angles: [Range<String.Index>: String] = [:],
                             values: [String: EngineValue],
                             request: Request?, aliases: [String: String] = [:], collectReferences: Bool = false,
                             bareLetters: Bool = false) -> BoundSource {
        let hasRepetendSyntax = Reading.mayContainRepetend(expression)
        guard !scopes.isEmpty || !angles.isEmpty || !values.isEmpty || collectReferences || hasRepetendSyntax ||
                bareLetters && expression.contains(where: \.isLetter) else {
            return BoundSource(source: expression, aliases: aliases)
        }
        var bound = BoundSource(source: "", aliases: aliases)
        var prefix = "SangiScope_"
        while expression.contains(prefix) { prefix += "_" }
        let conversion = Reading.conversions(in: expression).first?.lowerBound
        let tokens = expression.matches(of: Reading.token).filter { !$0.0.allSatisfy(\.isWhitespace) }
        var scope = ScopeRegion.Cursor(scopes)
        var unitContext = Reading.UnitContext(cellSeparators: Reading.matrixSpaces(in: expression))
        var locals: [String.Index: String] = [:]
        var cursor = expression.startIndex
        bound.source.reserveCapacity(expression.utf8.count)
        var kinds: [String: Int32] = [:]

        func kind(_ name: String) -> Int32 {
            if let found = kinds[name] { return found }
            let found = qalc_value_kind(name)
            kinds[name] = found
            return found
        }
        func nameInScope(_ name: String, allowBareLetter: Bool = true) -> String {
            let binders = scope.binders[name] ?? []
            if binders.isEmpty {
                if collectReferences || values[name] != nil { bound.references.insert(name) }
                if let value = values[name], let handle = value.handle {
                    if let alias = bound.aliases[name] { return alias }
                    let alias = prefix + String(bound.aliases.count)
                    bound.aliases[name] = alias
                    bound.symbols.merge(value.symbols) { current, _ in current }
                    if let request { qalc_request_bind(request.handle, alias, handle) }
                    return alias
                }
            }
            // Qalc substitutes an outer index throughout its operand. Give an inner
            // declaration of the same name a distinct symbol before native substitution.
            if binders.count > 1, let inner = binders.last, inner.eliminatesBinder, let binding = inner.binding {
                let local = locals[binding] ?? (prefix + "Local_" + name + "_" + String(locals.count))
                locals[binding] = local
                bound.symbols[local] = name
                return "\"\(local)\""
            }
            if binders.last?.quotedBinder == true
                || (!binders.isEmpty || scope.contextual > 0 ||
                    bareLetters && allowBareLetter && conversion == nil && name.count == 1 && name.first?.isLetter == true) &&
                    !Reading.nativeSymbols.contains(name)
                && !Reading.constants.contains(name.lowercased()) {
                bound.symbols[name] = name
                return "\"\(name)\""
            }
            return name
        }

        for (i, token) in tokens.enumerated() {
            let index = token.range.lowerBound
            scope.advance(to: index)
            bound.source += expression[cursor..<index]
            cursor = token.range.upperBound
            let name = String(token.0)
            guard conversion.map({ index < $0 }) ?? true else {
                bound.source += expression[index...]
                return bound
            }
            let contextual = scope.contextual > 0
            let explicitUnit = unitContext.consume(tokens, at: i, contextual: contextual, valueKind: kind,
                                                   hasBinding: { values[$0] != nil })
            if hasRepetendSyntax, let rational = Reading.exactRepetend(token.0) {
                // A bare function takes an adjacent power, postfix or unit with
                // a numeric argument. Keep that grammar when the ratio adds parentheses.
                if i > 0 {
                    let previous = tokens[i - 1]
                    if ["√", "∛"].contains(previous.0) || previous.range.upperBound < index
                        && previous.0.wholeMatch(of: Reading.name) != nil && qalc_is_function(String(previous.0)) != 0 {
                        bound.source += "+"
                    }
                }
                bound.source += rational
                continue
            }
            if let angle = angles[token.range] {
                if name == "°" {
                    if i > 0, tokens[i - 1].0.wholeMatch(of: Reading.name) != nil { bound.source += "*deg" }
                    else { bound.source += name }
                } else {
                    bound.source += angle
                }
                continue
            }
            let isName = token.0.wholeMatch(of: Reading.name) != nil
            if !isName, let symbol = Reading.bareSymbol(token.0), let binders = scope.binders[symbol],
               let binder = binders.last, binder.quotedBinder || binders.count > 1 && binder.eliminatesBinder {
                bound.source += nameInScope(symbol)
                continue
            }
            let shadowed = scope.binders[name]?.isEmpty == false
            let radixDigits = i >= 2 && tokens[i - 1].0 == "(" &&
                ["hex", "bin", "oct", "base"].contains(tokens[i - 2].0.lowercased())
            guard isName, !explicitUnit, !Reading.infixWords.contains(name.lowercased()),
                  !radixDigits, shadowed || !Reading.constants.contains(name.lowercased()) else {
                bound.source += name
                continue
            }
            let call = Reading.functionApplication(tokens, at: i,
                                                    contextual: contextual && !shadowed && values[name] == nil,
                                                    isFunction: { qalc_is_function($0) != 0 })
            if call {
                bound.source += name
                continue
            }
            let letters = name.map(String.init)
            let contextualProduct = contextual && Reading.splitContextualProduct(name) {
                scope.binders[$0]?.isEmpty == false
            }
            if !shadowed, values[name] == nil, letters.count > 1,
               contextualProduct || (letters.contains { values[$0] != nil || scope.binders[$0]?.isEmpty == false }
                   && letters.allSatisfy { values[$0] != nil || scope.binders[$0]?.isEmpty == false
                       || Reading.nativeSymbols.contains($0) || Reading.constants.contains($0) }
                   && qalc_is_function(name) == 0 && kind(name) == 0) {
                bound.source += "(" + letters.map { nameInScope($0) }.joined(separator: "*") + ")"
            } else {
                let looksLikeCall = i + 1 < tokens.count && tokens[i + 1].0 == "("
                bound.source += nameInScope(name, allowBareLetter: !looksLikeCall)
            }
        }
        bound.source += expression[cursor...]
        return bound
    }

    /// Native request creation and destruction are independent of the calculator, and cancellation is synchronized in CQalc.
    private final class Request: @unchecked Sendable {
        let handle = qalc_request_create()!
        deinit { qalc_request_destroy(handle) }
    }
}
