import CQalc

enum FormID: String, Codable, CaseIterable, Sendable {
    case exact, fraction, mixed, decimal, percent, scientific, engineering
    case hex, binary, octal, base, roman
    case factored, expanded, coefficients, combined, rectangular, polar, exponential
    case vertex, horner, collected
    case partialFractions = "partial-fractions"
    case longDivision = "long-division"
    case radians, degrees, turns, dms
    case mixedUnits = "mixed-units"
    case augmentedRREF = "augmented-rref"
    case boolean, number, rref, basis, residues, solutions, congruence, pair, bezout, tuple, list, latex, code
    case intervals, inequality
    case binaryWidth = "binary-width"
    case expandedTrig = "expanded-trig"
    case powerReduced = "power-reduced"
    case expandedLogs = "expanded-logs"
    case condensed
    case denested, series
    case date, weekday, duration, utc, offset, epoch
    case isoDate = "iso-date"
    case durationUnit = "duration-unit"
    case equation
    case weeksDays = "weeks-days"
    case calendarHours = "calendar-hours"
    case continuedFraction = "continued-fraction"

    var isExport: Bool { self == .latex || self == .code }

    var isTemporal: Bool {
        switch self {
        case .date, .isoDate, .weekday, .duration, .durationUnit, .utc, .offset, .epoch, .weeksDays, .calendarHours: true
        default: false
        }
    }

    var label: String { Words.byID[self]!.label }

    var isNumericRadix: Bool { self == .hex || self == .binary || self == .octal || self == .base }

    var isComplexView: Bool { self == .rectangular || isPhaseView }

    var isPhaseView: Bool { self == .polar || self == .exponential }

    var isAngleScale: Bool { self == .radians || self == .degrees || self == .turns }

    var isPolynomialView: Bool { self == .vertex || self == .horner || self == .collected }

    var isNamedRewrite: Bool {
        self == .expandedTrig || self == .powerReduced || self == .expandedLogs || self == .condensed || self == .denested
    }

    var isAlgebra: Bool {
        switch self {
        case .factored, .expanded, .combined, .partialFractions, .longDivision: true
        default: isPolynomialView
        }
    }

    var nativeID: QalcFormID {
        switch self {
        case .decimal: QALC_FORM_DECIMAL
        case .hex: QALC_FORM_HEX
        case .binary: QALC_FORM_BINARY
        case .binaryWidth: QALC_FORM_BINARY_WIDTH
        case .factored: QALC_FORM_FACTORED
        case .scientific: QALC_FORM_SCIENTIFIC
        case .base: QALC_FORM_BASE
        case .octal: QALC_FORM_OCTAL
        case .roman: QALC_FORM_ROMAN
        case .mixed: QALC_FORM_MIXED
        case .percent: QALC_FORM_PERCENT
        case .engineering: QALC_FORM_ENGINEERING
        case .continuedFraction: QALC_FORM_CONTINUED_FRACTION
        case .combined: QALC_FORM_COMBINED
        case .expanded: QALC_FORM_EXPANDED
        case .expandedTrig: QALC_FORM_EXPANDED_TRIG
        case .powerReduced: QALC_FORM_POWER_REDUCED
        case .expandedLogs: QALC_FORM_EXPANDED_LOGS
        case .condensed: QALC_FORM_CONDENSED
        case .denested: QALC_FORM_DENESTED
        case .series: QALC_FORM_SERIES
        case .coefficients: QALC_FORM_COEFFICIENTS
        case .vertex: QALC_FORM_VERTEX
        case .horner: QALC_FORM_HORNER
        case .collected: QALC_FORM_COLLECTED
        case .partialFractions: QALC_FORM_PARTIAL_FRACTIONS
        case .longDivision: QALC_FORM_LONG_DIVISION
        case .radians: QALC_FORM_RADIANS
        case .degrees: QALC_FORM_DEGREES
        case .turns: QALC_FORM_TURNS
        case .dms: QALC_FORM_DMS
        case .mixedUnits: QALC_FORM_MIXED_UNITS
        case .rectangular: QALC_FORM_RECTANGULAR
        case .polar: QALC_FORM_POLAR
        case .exponential: QALC_FORM_EXPONENTIAL
        case .augmentedRREF: QALC_FORM_AUGMENTED_RREF
        case .intervals: QALC_FORM_INTERVALS
        case .inequality: QALC_FORM_INEQUALITY
        default: QALC_FORM_EXACT
        }
    }
}

struct FormRequest: Sendable, Equatable {
    enum Parameter: Sendable, Equatable, Codable {
        case base(Int), places(Int), significantFigures(Int), nearest(String), exactDecimal, codeLanguage(CodeLanguage)
        case machineWord(MachineWord)
        case mixedUnits(MixedUnits)

        static let precisionLimit = MathOptions.decimalRange.upperBound

        var precisionLabel: String? {
            switch self {
            case .places(let n): "\(n) dp"
            case .significantFigures(let n): "\(n) \(n == 1 ? "sig fig" : "sig figs")"
            case .nearest(let value): "nearest \(value)"
            default: nil
            }
        }

        var precisionSpeech: String? {
            switch self {
            case .places(let n): "rounded to \(n) decimal \(n == 1 ? "place" : "places")"
            case .significantFigures(let n): "rounded to \(n) significant \(n == 1 ? "figure" : "figures")"
            case .nearest(let value): "rounded to the nearest \(value)"
            default: nil
            }
        }

        var isValidPrecision: Bool {
            switch self {
            case .places(let n): (0...Self.precisionLimit).contains(n)
            case .significantFigures(let n): (1...Self.precisionLimit).contains(n)
            case .nearest(let literal): Words.positiveStep(literal)
            default: false
            }
        }
    }

    let form: FormID
    var parameter: Parameter?

    init(_ form: FormID, parameter: Parameter? = nil) {
        self.form = form
        self.parameter = parameter
    }
}

struct EvaluationInput: Sendable {
    static let maxBytes = 200_000

    let source: String
    var request: FormRequest?
    var math = MathOptions()
    var copyStyle: ExactCopy = .plain
    var codeLanguage: CodeLanguage = .python

    init(_ source: String, request: FormRequest? = nil, math: MathOptions = MathOptions(),
         copyStyle: ExactCopy = .plain, codeLanguage: CodeLanguage = .python) {
        self.source = source
        self.request = request
        self.math = math
        self.copyStyle = copyStyle
        self.codeLanguage = codeLanguage
    }
}

enum ResultKind: String, Codable, Sendable {
    case integer, rational, complex, polynomial, boolean, angle, quantity, matrix, solutions, antiderivative, other
    case bezout, congruence, list, tuple
    case series
    case lineFit = "line-fit"
    case closedSum = "closed-sum"
    case date, duration, instant
    case calendarDays = "calendar-days"
    case exactReal = "exact-real"
    case rationalExpression = "rational-expression"
}

enum Fidelity: String, Codable, Sendable {
    case exact, rounded, estimate, enclosure
}

struct Producer: Sendable, Equatable {
    let name: String
}

struct Condition: Codable, Sendable, Equatable {
    struct Predicate: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case notEqual, nonzero, integerAtLeast, integerBelow }
        let kind: Kind
        var symbol: String? = nil
        var value: String? = nil
        var expression: String? = nil

        var divisor: String? {
            switch kind {
            case .nonzero: expression
            case .integerAtLeast, .integerBelow: nil
            case .notEqual:
                if let symbol, let value { "'\(symbol)'-(\(value))" } else { nil }
            }
        }
    }

    var text: String
    var vanished: Bool
    var predicate: Predicate
    var showExplicitly: Bool? = nil

    var spokenRestriction: String {
        if predicate.kind == .integerAtLeast, let symbol = predicate.symbol, let bound = predicate.value {
            return "\(symbol) is an integer and \(symbol) is at least \(bound)"
        }
        return text.replacingOccurrences(of: " ≠ ", with: " not equal to ")
    }
}

struct Branch: Sendable, Equatable {
    let conditions: [Condition]
    let text: String
}

enum Coverage: Sendable, Equatable {
    case complete, conditional([Branch]), searched(String, String), bracketed(String, String), provedEmpty, provedAll, partial

    enum Kind: String, Codable, Sendable {
        case complete, conditional, searched, bracketed, partial
        case provedEmpty = "proved-empty"
        case provedAll = "proved-all"
    }

    var kind: Kind {
        switch self {
        case .complete: .complete
        case .conditional: .conditional
        case .searched: .searched
        case .bracketed: .bracketed
        case .provedEmpty: .provedEmpty
        case .provedAll: .provedAll
        case .partial: .partial
        }
    }

    static func from(_ native: NativeResultMetadata?, answer: String) -> Self? {
        switch native?.coverage {
        case .complete: return .complete
        case .conditional:
            let conditions = native?.conditions ?? []
            let primary = Branch(conditions: conditions, text: answer)
            if native?.kind == .closedSum, let predicate = conditions.first?.predicate,
               let name = predicate.symbol, let lower = predicate.value {
                let empty = Condition(text: "\(name) ∈ ℤ, \(name) < \(lower.replacingOccurrences(of: "-", with: "−"))",
                                      vanished: false, predicate: .init(kind: .integerBelow, symbol: name, value: lower))
                return .conditional([primary, Branch(conditions: [empty], text: "0")])
            }
            return .conditional([primary] + (native?.solveAlternatives ?? []).map { Branch(conditions: [], text: $0) })
        case .searched, .bracketed:
            guard let lower = native?.searchLower, let upper = native?.searchUpper else { return nil }
            return native?.coverage == .bracketed ? .bracketed(lower, upper) : .searched(lower, upper)
        case .provedEmpty: return .provedEmpty
        case .provedAll: return .provedAll
        case .partial: return .partial
        case nil: return nil
        }
    }
}

struct ResultMetadata: Sendable {
    var kind: ResultKind
    var retainedFidelity: Fidelity
    var producer: Producer?
    var conditions: [Condition]
    var coverage: Coverage?
}

struct RenderedView: Sendable {
    let form: FormID
    let text: String
    let tree: MathNode?
    let displayFidelity: Fidelity
    let visibleConditions: [Condition]
    let copyText: String?
    let latex: String?
    let code: String?
    var roundedToZero = false
    var normalTailNote: String?
    var estimateNote: String?
}

struct StatusInfo: Sendable {
    let code: String?
    let message: String
    var action: String?
}

struct ResultStatus: Sendable {
    enum Validity: String, Codable, Sendable { case valid, undefined, invalidInput, unsupported }
    enum Request: String, Codable, Sendable { case completed, cancelled, timedOut, busy, partial, stale }

    var validity: Validity = .valid
    var request: Request = .completed
    var info: StatusInfo?

    var successful: Bool {
        request == .completed && (validity == .valid || validity == .undefined) &&
            !["form-not-applicable", "pick-one", "invalid-precision"].contains(info?.code)
    }
}

enum SelectionRule: String, Codable, Sendable {
    case canonical, explicit, fallback
    case notationExact = "notation-exact"
    case notationScientific = "notation-scientific"
    case notationDecimal = "notation-decimal"
    case operationDecimal = "operation-decimal"
    case measurement
}

struct DefaultSelection {
    let form: AnswerForm
    var rule: SelectionRule = .canonical

    var formatRequest: FormRequest? {
        switch rule {
        case .notationScientific: FormRequest(.scientific, parameter: .significantFigures(16))
        case .measurement: FormRequest(.decimal, parameter: .significantFigures(6))
        case .notationDecimal: FormRequest(.decimal)
        case .operationDecimal: FormRequest(.decimal, parameter: .exactDecimal)
        default: nil
        }
    }
}

struct Resolution: Sendable {
    var intent: LineIntent { sourceAnswer.intent }
    var measurement: MeasurementEstimate? { sourceAnswer.native?.measurement }
    var estimatedError: String? { sourceAnswer.native?.estimatedError }
    var retainedRootErrorBound: String? { sourceAnswer.native?.retainedRootErrorBound }
    var slot: String? {
        if sourceAnswer.native?.kind == .closedSum, let view {
            return [Answer.conditionText(view.visibleConditions), sourceAnswer.note].compactMap { $0 }.joined(separator: "  ·  ")
        }
        if let partialCofactorDigits { return "\(partialCofactorDigits)-digit unfactored cofactor" }
        if selected == .binaryWidth, let word = machineWord {
            let condition = sourceAnswer.conditionText
            return [condition, word.signedness].compactMap { $0 }.joined(separator: "  ·  ")
        }
        if let note = view?.normalTailNote ?? view?.estimateNote { return note }
        if sourceAnswer.native?.certifiedSpectrum == true, let view, view.displayFidelity != .exact {
            return "certified"
        }
        if selected?.isNamedRewrite == true || selected == .expanded && !sourceAnswer.isPolynomial {
            return view.flatMap { Answer.conditionText($0.visibleConditions) }
        }
        let note = sourceAnswer.isAffineSystem && selected != .solutions ? nil : sourceAnswer.note
        return view == nil || note?.hasPrefix("estimated error < ") == true ? nil : note
    }
    var value: EngineValue?
    var checkpoint: EngineValue?
    var metadata: ResultMetadata
    var requested: FormRequest?
    var selected: FormID?
    var selectedBy: SelectionRule
    var rowForms: [FormID]
    var namedForms: [FormID]
    var view: RenderedView?
    var status: ResultStatus

    fileprivate var sourceAnswer: Answer
    fileprivate let input: EvaluationInput
    fileprivate var defaultView: RenderedView?
    fileprivate var availableForms: FormOffers
    fileprivate let defaultStatus: ResultStatus
    fileprivate var partialCofactorDigits: String? = nil

    var presentationOffers: FormOffers { availableForms }
    var completionMath: MathOptions { input.math }
    var sourceHasUnits: Bool { sourceAnswer.isQuantity || metadata.kind == .duration }
    var mixedUnitFamily: MixedUnits? { sourceAnswer.native?.offers.mixedFamily }
    var hasWrittenSuffix: Bool { sourceAnswer.wordSpans.contains { $0.kind == .formWord } }
    var inputWordSpans: [Reading.WordSpan] { sourceAnswer.wordSpans }

    var completionForms: [FormID] {
        var forms = rowForms
        for id in namedForms + availableForms.equivalent.map(\.id) where !forms.contains(id) {
            forms.append(id)
        }
        // Some explicitly requested views are absent from the default row.
        var additional: [FormID] = [.decimal, .scientific, .engineering, .percent, .latex, .code]
        if mixedUnitFamily == .hoursMinutesSeconds { forms.append(.duration) }
        if sourceAnswer.native?.offers.rewrites?.hasViews == true {
            additional += [.expandedTrig, .powerReduced, .expandedLogs, .condensed]
        }
        if sourceAnswer.native?.statistics == true {
            if sourceAnswer.isInteger {
                additional += [.hex, .binary, .octal, .roman, .factored]
            } else {
                additional += [.fraction, .mixed]
            }
        }
        for id in additional where !forms.contains(id) {
            let language = sourceAnswer.codeLanguage ?? input.codeLanguage
            let offers = Resolver.offers(for: sourceAnswer,
                                         code: Resolver.availableCode(for: sourceAnswer, language: language), requested: id)
            if offers.contains(id: id) { forms.append(id) }
        }
        for id: FormID in [.hex, .binary, .octal] where !forms.contains(id) {
            if sourceAnswer.native?.offers.offersRadixFraction(id) == true { forms.append(id) }
        }
        return forms
    }

    func copyText(style: ExactCopy) -> String? {
        guard let view else { return nil }
        if let temporal = value?.temporal, !view.form.isExport { return temporal.copy(view.form, style: style) }
        if view.form == .decimal, let measurement { return measurement.copy + AnswerForm.conditionSuffix(view.visibleConditions, form: .decimal) }
        let text = view.form == .decimal && view.text.hasPrefix("≈ ") ? String(view.text.dropFirst(2)) : view.text
        return Resolver.copy(text, tree: view.tree, form: view.form, style: style,
                             caretIsXOR: input.math.caretIsXOR,
                             algebra: sourceAnswer.isPolynomial,
                             conditions: view.visibleConditions,
                             approximation: sourceAnswer.copyApproximation(form: view.form, fidelity: view.displayFidelity,
                                                                           input: input.source),
                             searchRange: sourceAnswer.searchRange, bracket: sourceAnswer.bracketScope,
                             solveAlternatives: sourceAnswer.solveAlternatives,
                             partialSolve: sourceAnswer.partialSolve, periodParameter: sourceAnswer.native?.periodParameter,
                             machineWord: machineWord)
    }

    var machineWord: MachineWord? {
        if case .machineWord(let word) = requested?.parameter { return word }
        return sourceAnswer.machineWord
    }
}

struct FormOffers: Sendable {
    var row: [AnswerForm] = []
    var named: [AnswerForm] = []
    var equivalent: [AnswerForm] = []
    var order: [AnswerForm] = []
    var deferred: [AnswerForm] = []

    func selecting(_ form: AnswerForm?) -> Self {
        var result = self
        if let form, equivalent.contains(form) {
            result.row = order.filter { $0 == form || row.contains($0) }
        }
        let overflow = result.row.dropFirst(6)
        result.named.insert(contentsOf: overflow, at: 0)
        result.row = Array(result.row.prefix(6))
        return result
    }

    func contains(_ form: AnswerForm) -> Bool {
        row.contains(form) || named.contains(form) || equivalent.contains(form)
    }

    func contains(id: FormID) -> Bool {
        row.contains { $0.id == id } || named.contains { $0.id == id } || equivalent.contains { $0.id == id }
    }
}

struct Resolver: Sendable {
    private let engine: Engine
    init(engine: Engine = Engine()) {
        self.engine = engine
    }

    static func defaultSelection(for answer: Answer) -> DefaultSelection {
        if let form = answer.value?.temporal?.forms.first { return DefaultSelection(form: form) }
        if answer.native?.measurement != nil { return DefaultSelection(form: .decimal) }
        if answer.kind == .lineFit { return DefaultSelection(form: .equation) }
        if answer.isRealSet { return DefaultSelection(form: .intervals) }
        if let form = answer.integerForms.first ?? answer.matrixForm { return DefaultSelection(form: form) }
        let kind = answer.native?.kind
        let canonical = answer.polynomialForm ?? (hasExactView(answer) || answer.native?.offers.rectangular == true ? exactChoice(for: answer) : .decimal)
        let scalar = answer.isReal && !answer.isQuantity && !answer.isSolve && !answer.isPolynomial
            && answer.tree?.isVector != true && !answer.text.contains("∞")
            && answer.intent != .compare && kind != .boolean && answer.native?.conversion != true
            && answer.native?.statistics != true
            && answer.native?.authoredUncertainty != true
        if scalar {
            switch answer.native?.authoredConstant == true ? .exact : answer.scalarNotation {
            case .exact where answer.retainedFidelity == .exact:
                return DefaultSelection(form: canonical, rule: .notationExact)
            case .scientific:
                return DefaultSelection(form: .scientific, rule: .notationScientific)
            case .decimal where answer.value != nil:
                return DefaultSelection(form: .decimal, rule: .notationDecimal)
            default: break
            }
        }
        if answer.native?.measurementDecimal == true, answer.value != nil {
            return DefaultSelection(form: .decimal, rule: .measurement)
        }
        if answer.native?.roundDecimal == true { return DefaultSelection(form: .decimal, rule: .operationDecimal) }
        return DefaultSelection(form: canonical)
    }

    private static func hasExactView(_ answer: Answer) -> Bool {
        answer.retainedFidelity == .exact
    }

    static func exactChoice(for answer: Answer) -> AnswerForm {
        if let form = answer.value?.temporal?.forms.first { return form }
        if answer.native?.kind == .series { return .series }
        if answer.kind == .lineFit { return .equation }
        if answer.native?.pairedGeometry == true { return .exact }
        if answer.native?.kind == .closedSum { return .factored }
        if answer.isRealSet { return .intervals }
        if answer.isAffineSystem { return .solutions }
        if answer.isCharacteristicPolynomial { return .expanded }
        if let form = answer.matrixForm { return form }
        if answer.native?.offers.rectangular == true { return .rectangular }
        if answer.isDefiniteCalculus || answer.native?.statistics == true { return .exact }
        return answer.native?.kind == .rational && answer.retainedFidelity == .exact ? .fraction : .exact
    }

    static func unavailablePrecision(for answer: Answer) -> String {
        answer.native?.measurement != nil ? "Measured constants use the uncertainty to set the displayed precision"
            : "Precision needs a finite real number or quantity"
    }

    static func acceptsPrecision(_ answer: Answer) -> Bool {
        (answer.isReal || answer.isQuantity) && !answer.isSolve && !answer.isPolynomial && !answer.text.contains("∞")
            && answer.native?.authoredUncertainty != true && answer.native?.measurement == nil
    }

    static func decimalPreviewMath(for answer: Answer, math: MathOptions) -> MathOptions {
        var options = math
        if answer.native?.kind == .exactReal, answer.retainedFidelity == .exact,
           math.decimalPlaces == MathOptions().decimalPlaces {
            options.decimalPlaces = answer.native?.exactErf == true ? 12 : 8
        }
        return options
    }

    static func requestedForm(_ id: FormID, for answer: Answer) -> FormID {
        if id == .offset, case .instant(let value) = answer.value?.temporal, value.offset == 0 { return .utc }
        if id == .exact, let form = answer.integerForms.first, form == .boolean || form == .tuple { return form.id }
        if id == .exact, hasExactView(answer) { return exactChoice(for: answer).id }
        if id == .fraction, answer.isInteger, hasExactView(answer) { return .exact }
        return id
    }

    func evaluate(_ input: EvaluationInput, preview: Bool = false) async -> Resolution {
        let answer = await engine.evaluateRetaining(input, preview: preview)
        let language = answer.codeLanguage ?? input.codeLanguage
        let wordRequest = answer.machineWord.map { FormRequest(.binaryWidth, parameter: .machineWord($0)) }
        let requested = answer.mixedUnitsRequest ?? answer.precision.map { FormRequest(.decimal, parameter: $0) } ??
            (input.request == nil || input.request == FormRequest(.binaryWidth) ? wordRequest : nil) ??
            (input.request == FormRequest(.base) ? answer.radixRequest ?? input.request : input.request) ??
            answer.radixRequest ?? (answer.writtenForm ?? answer.typed?.id).map { FormRequest($0) }
        let status = Self.status(for: answer)
        let metadata = ResultMetadata(kind: answer.kind,
                                      retainedFidelity: answer.native?.retainedFidelity ?? .exact,
                                      conditions: answer.native?.conditions ?? [], coverage: answer.coverage)
        let offersAnswer = status.validity == .valid && status.request == .completed && !answer.text.isEmpty
        let available = offersAnswer
            ? Self.offers(for: answer, code: Self.availableCode(for: answer, language: language),
                          requested: answer.formConflict ? nil : requested?.form)
            : FormOffers()
        let primaryIntegerForm = answer.integerForms.first
        let sourceForm: FormID = if answer.kind == .lineFit {
            .equation
        } else {
            primaryIntegerForm?.id ?? answer.polynomialForm?.id ??
                (answer.authoredForm.flatMap { $0.isRadix && answer.numericRadixRequest == nil && available.contains($0) ? $0.id : nil }
                 ?? (Self.hasExactView(answer) || answer.native?.offers.rectangular == true ? Self.exactChoice(for: answer).id : .decimal))
        }
        let shown = primaryIntegerForm.flatMap(answer.displayingIntegerForm) ?? answer
        let defaultView: RenderedView? = if answer.isUndefinedComparison {
            Self.undefinedView
        } else if offersAnswer {
            Self.render(shown, as: sourceForm, in: input, metadata: metadata, original: answer, language: language)
        } else { nil }
        var resolution = Resolution(value: answer.value, checkpoint: answer.checkpoint, metadata: metadata,
                                    requested: requested, selected: offersAnswer ? defaultView?.form : nil, selectedBy: .canonical,
                                    rowForms: available.selecting(nil).row.map(\.id),
                                    namedForms: available.selecting(nil).named.map(\.id), view: defaultView,
                                    status: status, sourceAnswer: answer, input: input,
                                    defaultView: defaultView, availableForms: available, defaultStatus: status)
        guard offersAnswer else { return resolution }
        let defaultSelection = Self.defaultSelection(for: answer)
        if answer.formConflict {
            resolution = await selectDefault(defaultSelection, of: resolution)
            resolution.selectedBy = .fallback
            resolution.status.info = status.info
            return resolution
        }
        if answer.diagnostic?.code == "invalid-precision" {
            resolution = await selectDefault(defaultSelection, of: resolution)
            resolution.selectedBy = .fallback
            return resolution
        }
        if let requested {
            if requested.form == .factored, Self.isTrivialInteger(answer) || answer.native?.offers.derivedInteger == true {
                resolution = await selectDefault(defaultSelection, of: resolution)
                resolution.selectedBy = .fallback
                resolution.status.info = StatusInfo(code: "form-not-applicable",
                    message: Self.unavailable(.factored, source: answer, language: input.codeLanguage))
                return resolution
            }
            if requested.form == .factored, let message = answer.message,
               message.hasPrefix("Factored needs") || message == "Zero has no prime factorization" {
                resolution = await selectDefault(defaultSelection, of: resolution)
                resolution.selectedBy = .fallback
                resolution.status.info = StatusInfo(code: "form-not-applicable", message: message)
                return resolution
            }
            let explicit = await view(requested, of: resolution)
            guard explicit.status.info?.code == "form-not-applicable" else { return explicit }
            if requested.form.isNumericRadix, answer.native?.kind == .rational { return explicit }
            resolution = await selectDefault(defaultSelection, of: resolution)
            resolution.selectedBy = .fallback
            resolution.status = explicit.status
            return resolution
        }
        guard answer.authoredForm?.isRadix != true || answer.numericRadixRequest != nil else { return resolution }
        return await selectDefault(defaultSelection, of: resolution)
    }

    private func selectDefault(_ selection: DefaultSelection, of resolution: Resolution) async -> Resolution {
        guard let request = selection.formatRequest else {
            var result = resolution
            result.selectedBy = selection.rule
            return result
        }
        let selected = await select(request, of: resolution, rule: selection.rule)
        return selected.status.info?.code == "form-not-applicable" ? resolution : selected
    }

    func view(_ request: FormRequest, of resolution: Resolution) async -> Resolution {
        await select(request, of: resolution, rule: .explicit)
    }

    func completionPreview(_ request: FormRequest, of resolution: Resolution) async -> Answer? {
        let form = request.form
        if resolution.selected != form, form.isAlgebra || form == .continuedFraction { return nil }
        if form == .duration, resolution.mixedUnitFamily == .hoursMinutesSeconds, let value = resolution.value {
            return await engine.previewDuration(of: value, math: resolution.completionMath)
        }
        let result = resolution.selected == form && (request.parameter == nil || request == resolution.requested)
            ? resolution : await view(request, of: resolution)
        guard result.status.successful, result.selected == form, let view = result.view else { return nil }
        let tree = form == .latex || form == .code ? nil : view.tree
        return Answer(text: view.text, approximate: view.displayFidelity != .exact, tree: tree)
    }

    private static let undefinedView = RenderedView(form: .exact, text: "undefined", tree: nil,
                                                    displayFidelity: .exact, visibleConditions: [],
                                                    copyText: "undefined", latex: nil, code: nil)

    /// Build the same presentation from the bar's already scheduled work.
    static func presentation(source: Answer, shown: Answer, form: AnswerForm, offers: FormOffers,
                             input: EvaluationInput, rule: SelectionRule = .canonical) -> Resolution {
        let metadata = ResultMetadata(kind: source.kind,
                                      retainedFidelity: source.retainedFidelity,
                                      conditions: source.conditions, coverage: source.coverage)
        let view = source.isUndefinedComparison ? undefinedView
            : RenderedView(form: form.id, text: shown.text, tree: shown.tree,
                           displayFidelity: metadata.retainedFidelity == .estimate ? .estimate
                               : shown.approximate ? .rounded : metadata.retainedFidelity,
                           visibleConditions: shown.visibleConditions, copyText: nil, latex: nil, code: nil,
                           normalTailNote: source.normalEndpointNote(for: shown, form: form.id))
        let status = Self.status(for: shown)
        return Resolution(value: source.value, checkpoint: shown.checkpoint, metadata: metadata,
                          requested: input.request, selected: source.isUndefinedComparison ? nil : form.id, selectedBy: rule,
                          rowForms: offers.row.map(\.id), namedForms: offers.named.map(\.id), view: view, status: status,
                          sourceAnswer: source, input: input, defaultView: view, availableForms: offers, defaultStatus: status)
    }

    private func select(_ requested: FormRequest, of resolution: Resolution, rule: SelectionRule) async -> Resolution {
        let request = if requested == FormRequest(.mixedUnits), let authored = resolution.sourceAnswer.mixedUnitsRequest {
            authored
        } else if requested == FormRequest(.binaryWidth), let word = resolution.machineWord {
            FormRequest(.binaryWidth, parameter: .machineWord(word))
        } else { requested }
        var next = resolution
        let explicit = rule == .explicit
        if explicit { next.requested = request }
        let source = resolution.sourceAnswer
        let form = Self.requestedForm(request.form, for: source)
        var language = source.codeLanguage ?? resolution.input.codeLanguage
        if case .codeLanguage(let requestedLanguage) = request.parameter { language = requestedLanguage }
        next.status = resolution.defaultStatus
        if Task.isCancelled {
            next.status = ResultStatus(request: .cancelled, info: StatusInfo(code: "cancelled", message: "Stopped"))
            return next
        }
        guard resolution.defaultView != nil, next.status.validity == .valid else { return next }
        if let parameter = request.parameter, parameter.precisionLabel != nil, !parameter.isValidPrecision {
            next.status.info = StatusInfo(code: "invalid-precision", message: "Invalid precision setting")
            next.selectedBy = .fallback
            return next
        }
        var offered = Self.offers(for: source, code: Self.availableCode(for: source, language: language), requested: form)
        if form == .base, case .base(let base) = request.parameter, (2...36).contains(base),
           Self.acceptsRadix(source), !offered.contains(.base) { offered.named.append(.base) }
        let choice = offered.order.first { $0.id == form } ?? offered.named.first { $0.id == form }
        let precision = request.parameter?.precisionLabel != nil
        let eligible = form == .binaryWidth && source.native?.offers.derivedInteger != true || choice.map { offered.contains($0) } == true && (!precision || Self.acceptsPrecision(source))
        var shown: RenderedView?
        var refusal: String?
        if eligible {
            if form == resolution.defaultView?.form,
               form != .decimal || rule != .notationDecimal,
               request.parameter == nil || request == source.radixRequest {
                shown = resolution.defaultView
            } else if let choice, let integerView = source.displayingIntegerForm(choice) {
                shown = Self.render(integerView, as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if form == .decimal, !source.isInteger, !source.hasDecimal, !source.approximate,
                      request.parameter == nil {
                shown = Self.render(source, as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if form == .latex, let tree = source.tree {
                let latex = source.visibleConditions.isEmpty || source.native?.kind == .closedSum
                    ? tree.latex : AnswerForm.conditionedLatex(tree.latex)
                shown = Self.render(Answer(text: latex), as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if form == .code, let code = Self.availableCode(for: source, language: language) ?? source.tree?.code(language) {
                shown = Self.render(Answer(text: code), as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if let value = resolution.value, ![.latex, .code].contains(form),
                      form != .base || request.parameter != nil || source.radixRequest?.parameter != nil,
                      source.isPolynomial || !form.isAlgebra || form == .factored || form == .expanded {
                let concrete = form == .base && request.parameter == nil ? source.radixRequest ?? request : request
                let formatted = if explicit {
                    await engine.format(concrete, value: value, math: form == .decimal && concrete.parameter == nil
                        ? Self.decimalPreviewMath(for: source, math: resolution.input.math) : resolution.input.math)
                } else {
                    await engine.formatAutomatic(concrete, value: value, math: resolution.input.math)
                }
                let status = Self.status(for: formatted)
                if form == .binaryWidth, status.validity == .invalidInput, status.request == .completed {
                    next.status = status
                    next.view = nil
                    next.selected = nil
                    next.selectedBy = .fallback
                    next.rowForms = []
                    next.namedForms = []
                    return next
                }
                if status.request != .completed || formatted.nativeStatus == QALC_STATUS_SIZE_LIMIT ||
                    (form == .factored && source.isInteger && formatted.nativeStatus == QALC_STATUS_ERROR) {
                    next.status = status
                    next.checkpoint = formatted.checkpoint
                    next.selectedBy = .fallback
                    if form == .factored, source.authoredForm?.id == .factored, formatted.coverage == .partial {
                        next.metadata.coverage = .partial
                        next.partialCofactorDigits = formatted.note
                        next.selected = formatted.text.isEmpty ? nil : .factored
                        next.view = formatted.text.isEmpty ? nil
                            : Self.render(formatted, as: form, in: resolution.input, metadata: next.metadata,
                                          original: source, language: language)
                    }
                    return next
                }
                if status.validity == .valid && !formatted.text.isEmpty {
                    next.status.info = status.info ?? next.status.info
                    if form == .base, case .base(let base) = concrete.parameter, concrete == source.radixRequest {
                        next.sourceAnswer.verifiedFractionRadix = base
                    }
                    shown = Self.render(formatted, as: form, in: resolution.input, metadata: resolution.metadata,
                                        original: source, language: language, decorate: !explicit || form == .decimal || form == .dms || form.isAngleScale || form.isPhaseView,
                                        machineWord: next.machineWord)
                } else if status.validity == .unsupported {
                    refusal = status.info?.message
                }
            }
        }
        if Task.isCancelled {
            next.status = ResultStatus(request: .cancelled, info: StatusInfo(code: "cancelled", message: "Stopped"))
            return next
        }
        guard let shown else {
            let fallback = resolution.availableForms.selecting(nil)
            next.rowForms = fallback.row.map(\.id)
            next.namedForms = fallback.named.map(\.id).filter { !form.isNumericRadix || $0 != form }
            next.view = resolution.defaultView
            next.selected = next.view?.form
            next.selectedBy = .fallback
            next.status.info = StatusInfo(code: "form-not-applicable", message: refusal ?? (precision
                ? Self.unavailablePrecision(for: source) : Self.unavailable(form, source: source, language: language)))
            return next
        }
        next.view = shown
        next.selected = form
        next.selectedBy = rule
        if form == .binaryWidth {
            next.sourceAnswer.machineWord = next.machineWord
            next.sourceAnswer.verifiedMachineWord = true
            if !offered.contains(.binaryWidth) {
                offered.row.append(.binaryWidth)
                offered.order.append(.binaryWidth)
            }
        }
        if shown.roundedToZero, source.isReal, !offered.contains(.scientific) { offered.named.append(.scientific) }
        let selected = offered.selecting(explicit && choice.map(offered.equivalent.contains) == true ? choice : source.authoredForm)
        next.rowForms = selected.row.map(\.id)
        next.namedForms = selected.named.map(\.id)
        return next
    }

    private static func render(_ answer: Answer, as form: FormID, in input: EvaluationInput,
                               metadata: ResultMetadata, original: Answer, language: CodeLanguage,
                               decorate: Bool = false, machineWord: MachineWord? = nil) -> RenderedView {
        let fidelity = if form == .latex || form == .code {
            original.native?.displayFidelity ?? metadata.retainedFidelity
        } else if metadata.retainedFidelity == .estimate {
            Fidelity.estimate
        } else {
            answer.native?.displayFidelity ?? metadata.retainedFidelity
        }
        let tree = form == .latex || form == .code ? original.tree : answer.tree
        let conditions = (answer.native?.conditions ?? metadata.conditions).filter { form == .code || $0.vanished }
        let normalTailNote = original.normalEndpointNote(for: answer, form: form)
        let display = normalTailNote != nil || decorate && !form.isNumericRadix || form == .engineering || form == .percent ||
            form == .decimal && original.native?.certifiedSpectrum == true
        let text = if (form == .dms && decorate || form == .continuedFraction) && fidelity != .exact {
            "≈ " + answer.text
        } else { display ? displayText(answer) : answer.text }
        return RenderedView(form: form, text: text,
                            tree: tree, displayFidelity: fidelity,
                            visibleConditions: conditions,
                            copyText: (form.isExport ? nil : original.value?.temporal).map {
                                $0.copy(form, style: input.copyStyle)
                            } ?? original.native?.measurement.map {
                                $0.copy + AnswerForm.conditionSuffix(conditions, form: form)
                            } ?? copy(answer.text, tree: tree, form: form, style: input.copyStyle,
                                           caretIsXOR: input.math.caretIsXOR,
                                           algebra: original.isPolynomial,
                                           conditions: conditions,
                                           approximation: original.copyApproximation(form: form, fidelity: fidelity, input: input.source),
                                           searchRange: original.searchRange, bracket: original.bracketScope,
                                           solveAlternatives: original.solveAlternatives,
                                           partialSolve: original.partialSolve, periodParameter: original.native?.periodParameter,
                                           machineWord: machineWord),
                            latex: tree?.latex, code: availableCode(for: original, language: language) ??
                                ((form == .code) ? answer.text : nil), roundedToZero: answer.native?.roundedToZero == true,
                            normalTailNote: normalTailNote,
                            estimateNote: form == .decimal && fidelity == .estimate &&
                                answer.note?.hasPrefix("estimated error < ") == true ? answer.note : nil)
    }

    static func displayText(_ answer: Answer) -> String {
        let text = displayExponents(answer.text)
        if case .solutions = answer.tree { return text }
        return answer.approximate ? "≈ " + text : text
    }

    static func displayExponents(_ text: String) -> String {
        text.replacing(/[Ee]([+−-]?)([0-9]+)/) { match in
            let digits = "⁰¹²³⁴⁵⁶⁷⁸⁹"
            let sign = match.1 == "-" || match.1 == "−" ? "⁻" : ""
            let exponent = match.2.compactMap(\.wholeNumberValue).map { digit in
                digits[digits.index(digits.startIndex, offsetBy: digit)]
            }
            return " × 10" + sign + String(exponent)
        }
    }

    /// Switch after Decimal has rounded, keeping the same digits in the value's view.
    static func scientificOutsideDecimalRange(_ text: String) -> String? {
        guard let value = text.wholeMatch(of: /([−-]?)([0-9]+)(?:\.([0-9]+))?/) else { return nil }
        let digits = value.2 + (value.3 ?? "")
        let nonzero = digits.drop(while: { $0 == "0" })
        guard !nonzero.isEmpty else { return nil }
        let exponent = value.2.count - (digits.count - nonzero.count) - 1
        guard exponent < -3 || exponent >= 6 else { return nil }
        let significant = String(nonzero.reversed().drop(while: { $0 == "0" }).reversed())
        return String(value.1) + significant.prefix(1) +
            (significant.count > 1 ? "." + significant.dropFirst() : "") + "E" + String(exponent)
    }

    private static func status(for answer: Answer) -> ResultStatus {
        let message = answer.message
        let info: StatusInfo?
        if let outcome = Status.mathematicalOutcome(answer) { return ResultStatus(info: outcome) }
        if answer.diagnostic?.code == "integral-variable" {
            return ResultStatus(validity: .unsupported,
                                info: StatusInfo(code: "integral-variable", message: message ?? "Choose the variable of integration"))
        }
        switch answer.nativeStatus {
        case QALC_STATUS_STOPPED:
            return ResultStatus(request: .cancelled, info: StatusInfo(code: "cancelled", message: "Stopped"))
        case QALC_STATUS_TIMEOUT:
            return ResultStatus(request: .timedOut, info: StatusInfo(code: "timed-out", message: "Stopped after 30 s",
                                                                   action: answer.checkpoint == nil ? "Retry" : "Keep going"))
        case QALC_STATUS_BUSY:
            return ResultStatus(request: .busy, info: StatusInfo(code: "busy", message: "Busy with an earlier calculation"))
        case QALC_STATUS_SIZE_LIMIT:
            return ResultStatus(validity: .invalidInput, info: StatusInfo(code: "size-limit", message: message ?? "Size limit exceeded"))
        case QALC_STATUS_PRIME_SEARCH_BUDGET:
            return ResultStatus(validity: .unsupported,
                                info: StatusInfo(code: "prime-search-budget", message: message ?? "Prime search reached its limit"))
        case QALC_STATUS_PROBABLE_PRIME:
            return ResultStatus(validity: .unsupported,
                                info: StatusInfo(code: "probable-prime", message: message ?? "Closest candidate is a probable prime"))
        case QALC_STATUS_UNDEFINED:
            return ResultStatus(validity: .undefined, info: StatusInfo(code: "undefined", message: message ?? "Undefined"))
        case QALC_STATUS_DIVERGENT:
            return ResultStatus(validity: .undefined, info: StatusInfo(code: "divergent", message: message ?? "Integral diverges"))
        case QALC_STATUS_SYMBOLIC_BOUND:
            return ResultStatus(validity: .unsupported,
                                info: StatusInfo(code: "symbolic-bound", message: message ?? "Finite range needs numeric bounds",
                                                 action: answer.diagnostic?.fix?.label))
        case QALC_STATUS_UNDECIDABLE:
            return ResultStatus(info: StatusInfo(code: "undecidable-comparison",
                                                 message: message ?? "Can't decide: too close to call at 50 digits"))
        case QALC_STATUS_SEARCH_MISS:
            return ResultStatus(info: StatusInfo(code: "search-miss", message: "No root found in −20…20"))
        case QALC_STATUS_UNSUPPORTED:
            return ResultStatus(validity: .unsupported, info: StatusInfo(code: "unsupported", message: message ?? "Unsupported result"))
        default: break
        }
        if answer.stopped {
            return ResultStatus(request: .cancelled, info: StatusInfo(code: "cancelled", message: "Stopped"))
        }
        if answer.native?.coverage == .provedEmpty {
            info = StatusInfo(code: "proved-empty", message: message ?? answer.text)
        } else if answer.native?.coverage == .provedAll, let message {
            info = StatusInfo(code: "proved-all", message: message)
        } else if answer.isError || answer.text.isEmpty {
            return ResultStatus(validity: .invalidInput,
                                info: StatusInfo(code: answer.diagnostic?.code ?? "invalid-input", message: message ?? "No answer",
                                                 action: answer.diagnostic?.fix?.label))
        } else {
            info = message.map { StatusInfo(code: answer.diagnostic?.code, message: $0, action: answer.diagnostic?.fix?.label) }
        }
        return ResultStatus(info: info)
    }

    static func unavailable(_ form: FormID, source: Answer, language: CodeLanguage) -> String {
        if source.native?.measurement != nil { return "Measured constants use the uncertainty to set the displayed precision" }
        let plainNumber = !source.isQuantity && !source.isSolve && source.tree?.isVector != true
        return switch form {
        case .factored where source.isCharacteristicPolynomial:
            "This polynomial has no Factored view"
        case .factored where isTrivialInteger(source):
            source.text == "0" ? "Zero has no prime factorization" : "Factored needs an integer with magnitude at least 2"
        case _ where [.hex, .binary, .octal, .base, .binaryWidth, .factored].contains(form) && source.native?.offers.derivedInteger == true:
            "\(form.label) needs an integer expression"
        case .hex where !plainNumber, .binary where !plainNumber:
            "\(form.label) needs a plain number"
        case .hex, .binary, .factored:
            "\(form.label) needs a whole number"
        case .scientific:
            "Scientific needs a real number"
        case .continuedFraction:
            "Continued fraction needs a finite real number"
        case .fraction:
            "Fraction needs an exact rational number"
        case .exact:
            "Exact needs an exact value"
        case .octal:
            "Octal needs a whole number"
        case .roman:
            "Roman needs a whole number from 1 to 9999"
        case .latex:
            "This answer has no LaTeX form"
        case .code:
            "This answer has no \(language.rawValue) form"
        case .partialFractions:
            "Partial fractions needs a single-variable rational expression"
        case .longDivision, .combined:
            "\(form.label) needs a rational expression"
        case .expanded where source.native?.offers.rewrites?.contains(.topLog) == true, .expandedLogs:
            source.native?.offers.expandedLogsRequirement.map { "Expanded logs needs \($0)" } ?? "No supported rewrite found"
        case .condensed:
            source.native?.offers.condensedRequirement.map { "Condensed needs \($0)" } ?? "No supported rewrite found"
        case .expanded where source.native?.offers.rewrites?.contains(.topTrig) == true, .expandedTrig, .powerReduced, .denested:
            "No supported rewrite found"
        case .expanded:
            "Expanded needs an algebraic expression"
        case .coefficients:
            "Coefficients needs a polynomial or line fit"
        case .equation:
            "Equation needs a line fit"
        case .vertex:
            "Vertex form needs a quadratic"
        case .horner:
            "Horner form needs a single-variable polynomial"
        case .collected:
            "Collected needs a polynomial and a variable"
        case .intervals, .inequality:
            "\(form.label) needs a real solution set"
        case .polar, .exponential:
            "\(form.label) needs a nonzero complex number"
        case .rectangular:
            "\(form.label) needs a complex number"
        case .mixed:
            "Mixed needs a fraction larger than 1"
        case .radians, .degrees, .turns, .dms:
            "\(form.label) needs an angle"
        case .mixedUnits:
            "Mixed units needs a compatible length, time or mass"
        case .date, .isoDate, .weekday:
            "\(form.label) needs a calendar date"
        case .duration, .durationUnit:
            "\(form.label) needs elapsed time"
        case .utc, .offset, .epoch:
            "\(form.label) needs a timestamp with an explicit offset"
        case .engineering, .percent:
            "\(form.label) needs a real number"
        default:
            "\(form.label) does not apply to this answer"
        }
    }

    static func availableCode(for answer: Answer, language: CodeLanguage) -> String? {
        answer.codeViews[language]
    }

    private static func acceptsRadix(_ answer: Answer) -> Bool {
        answer.isInteger && answer.native?.offers.derivedInteger != true ||
            answer.native?.kind == .rational && answer.retainedFidelity == .exact
    }

    static func offers(for exact: Answer, code: String?, requested: FormID? = nil) -> FormOffers {
        var offers = baseOffers(for: exact, code: code, requested: requested)
        if exact.verifiedMachineWord || exact.isInteger && acceptsRadix(exact) && exact.machineWord?.isValid == true {
            offers.row.append(.binaryWidth)
            offers.order.append(.binaryWidth)
        }
        return offers
    }

    private static func isTrivialInteger(_ answer: Answer) -> Bool {
        answer.isInteger && ["0", "1", "−1", "-1"].contains(answer.text)
    }

    private static func baseOffers(for exact: Answer, code: String?, requested: FormID?) -> FormOffers {
        if var row = exact.value?.temporal?.forms {
            if exact.kind == .calendarDays {
                row.append(.latex)
                if code != nil { row.append(.code) }
            }
            return FormOffers(row: row, order: row)
        }
        if exact.native?.measurement != nil {
            return FormOffers(row: [.decimal], order: [.decimal])
        }
        if exact.native?.kind == .series {
            let row: [AnswerForm] = [.series, .latex]
            return FormOffers(row: row, order: row)
        }
        if exact.kind == .lineFit {
            let row: [AnswerForm] = [.equation, .coefficients, .latex]
            return FormOffers(row: row, order: row)
        }
        if exact.native?.pairedGeometry == true {
            let order: [AnswerForm] = [.exact, .decimal, .latex]
            let row: [AnswerForm] = if !hasExactView(exact) { [.decimal, .latex] }
                else if exact.hasDecimal || requested == .decimal || exact.authoredForm == .decimal { order }
                else { [.exact, .latex] }
            let authored = exact.authoredForm?.id
            let integerForms: [AnswerForm] = exact.isInteger && acceptsRadix(exact)
                ? [.hex, .binary, .octal] + (isTrivialInteger(exact) ? [] : [.factors]) +
                  (exact.supportsRoman ? [.roman] : []) : []
            let named = integerForms.filter { $0.id == requested || $0.id == authored }
            return FormOffers(row: row, named: named, order: order)
        }
        if exact.native?.kind == .closedSum {
            let order: [AnswerForm] = [.factored, .expanded, .latex]
            return exact.native?.sameClosedSumForms == true
                ? FormOffers(row: [.factored, .latex], equivalent: [.expanded], order: order)
                : FormOffers(row: order, order: order)
        }
        if exact.native?.kind == .antiderivative {
            let row: [AnswerForm] = [.exact, .latex]
            guard exact.native?.antiderivativePolynomial == true else { return FormOffers(row: row, order: row) }
            // The verified polynomial already arrives expanded. Factoring is computed on demand.
            return FormOffers(row: row, named: [.factors], equivalent: [.expanded],
                              order: [.exact, .factors, .expanded, .latex], deferred: [.factors])
        }
        if exact.isCharacteristicPolynomial {
            let row: [AnswerForm] = [.expanded, .coefficients, .latex]
            return FormOffers(row: row, order: row)
        }
        if exact.isAffineSystem {
            let row: [AnswerForm] = [.solutions, .augmentedRREF, .latex]
            return FormOffers(row: row, order: row)
        }
        if exact.isBracketedSolve {
            let numeric: [AnswerForm] = [.decimal, .scientific, .latex]
            if exact.retainedFidelity != .exact { return FormOffers(row: numeric, order: numeric) }
            let order: [AnswerForm] = [.exact] + numeric
            if exact.hasDecimal { return FormOffers(row: order, order: order) }
            let shortInteger = if case .solutions(_, _, let roots, _) = exact.tree, let root = roots.first,
                                  case .number(let text) = root.unsignedTerm ?? root {
                text.wholeMatch(of: /[0-9]/) != nil
            } else { false }
            let row: [AnswerForm] = shortInteger ? [.exact, .latex] : [.exact, .scientific, .latex]
            let named = numeric.filter { $0.id == requested && !row.contains($0) }
            return FormOffers(row: row, named: named, order: order)
        }
        let interval = Engine.signposts.beginInterval("Form eligibility", id: Engine.signposts.makeSignpostID())
        defer { Engine.signposts.endInterval("Form eligibility", interval) }
        if exact.isUndefinedComparison { return FormOffers() }
        if exact.isRealSet {
            let row: [AnswerForm] = [.intervals, .inequality, .latex]
            return FormOffers(row: row, order: row)
        }
        if case .solutionSet = exact.tree {
            return FormOffers(row: [.exact, .latex], order: [.exact, .latex])
        }
        if exact.native?.kind == .solutions, !exact.solveAlternatives.isEmpty ||
            (exact.tree?.hasSymbolicRoots == true && !exact.approximate) {
            return FormOffers(row: [.exact, .latex], order: [.exact, .latex])
        }
        let integerForms = exact.integerForms
        if !integerForms.isEmpty { return FormOffers(row: integerForms, order: integerForms) }
        if case .plot = exact.tree { return FormOffers() }
        if let matrixForm = exact.matrixForm {
            var row = [matrixForm]
            if matrixForm == .rref && exact.hasDecimal { row.append(.decimal) }
            if matrixForm != .exact { row.append(.latex) }
            // Even when the cells are integers, an explicit Decimal request is valid.
            let named: [AnswerForm] = matrixForm == .rref && !exact.hasDecimal && requested == .decimal ? [.decimal] : []
            return FormOffers(row: row, named: named, order: row)
        }
        let authored = exact.authoredForm
        let automatic = defaultSelection(for: exact).form
        let denestable = exact.native?.offers.rewrites?.contains(.denested) == true
        if requested == .denested || authored == .denested,
           denestable || exact.native?.offers.rewrites?.contains(.alreadyDenested) == true {
            let row: [AnswerForm] = [.exact, .decimal, .latex]
            if requested == nil || requested == .denested || row.contains(where: { $0.id == requested }) {
                return FormOffers(row: row, named: [.denested], order: row)
            }
        }
        if let rewrites = exact.native?.offers.rewrites, rewrites.hasViews,
           authored?.isRewrite == true || requested.map({ $0.isNamedRewrite || $0 == .expanded }) == true {
            let trig: AnswerForm = rewrites.contains(.topTrig) && requested != .expandedTrig && authored != .expandedTrig
                ? .expanded : .expandedTrig
            let logs: AnswerForm = rewrites.contains(.topLog) && requested != .expandedLogs && authored != .expandedLogs
                ? .expanded : .expandedLogs
            var row: [AnswerForm] = [.exact]
            if rewrites.contains(.trig) { row.append(trig) }
            if rewrites.contains(.power) { row.append(.powerReduced) }
            if rewrites.contains(.logs) { row.append(logs) }
            if rewrites.contains(.condensed) { row.append(.condensed) }
            row.append(.latex)
            return FormOffers(row: row, order: row)
        }
        if let native = exact.native, native.offers.rectangular || native.offers.phaseEligible {
            var row = AnswerForm.complex
            if !native.offers.rectangular {
                if hasExactView(exact) { row[0] = .exact }
                else { row.removeFirst() }
            }
            if !native.offers.phaseEligible || native.authoredUncertainty { row.removeAll { $0.id.isPhaseView } }
            if code == nil { row.removeAll { $0 == .code } }
            return FormOffers(row: row, order: row)
        }
        if let form = exact.polynomialForm, !exact.isPolynomial, form == .factored || form == .expanded {
            let row: [AnswerForm] = [.exact, form, .latex] + (code == nil ? [] : [.code])
            return FormOffers(row: row, order: row)
        }
        if exact.isPolynomial {
            if case .text? = exact.tree { return FormOffers(row: [.exact], order: [.exact]) }
            let rational = exact.polynomialForms.contains(.combined)
            let order: [AnswerForm] = exact.polynomialForms.isEmpty ? [.exact, .latex] : rational
                ? [.combined, .factored, .partialFractions, .division, .expanded, .latex]
                : [.expanded, .factored, .vertex, .latex]
            var offers = FormOffers(order: order)
            for form in order where !form.isLegacyPolynomial && form != .vertex || exact.polynomialForms.contains(form) {
                let bit = form.isLegacyPolynomial ? 1 << (form.rawValue - AnswerForm.combined.rawValue) : 0
                if exact.equivalentAlgebra & bit != 0 {
                    offers.equivalent.append(form)
                } else if exact.deferredAlgebra & bit != 0 {
                    offers.named.append(form)
                    offers.deferred.append(form)
                } else {
                    offers.row.append(form)
                }
            }
            if let views = exact.native?.offers {
                let polynomialViews: [(AnswerForm, Bool?, Bool?)] = [
                    (.vertex, views.vertex, views.sameVertex),
                    (.horner, views.horner, views.sameHorner),
                    (.collected, views.collected, views.sameCollected),
                ]
                for (form, applicable, equivalent) in polynomialViews
                    where applicable == true || exact.polynomialForm == form {
                    if equivalent == true && (form == .vertex && !rational ||
                        exact.polynomialForm != form && requested != form.id) {
                        offers.equivalent.append(form)
                    } else if form == .vertex && !rational {
                        let index = offers.row.firstIndex(of: .latex) ?? offers.row.endIndex
                        offers.row.insert(form, at: index)
                    } else {
                        offers.named.append(form)
                    }
                    if !offers.order.contains(form) { offers.order.append(form) }
                }
            }
            if code != nil, requested == .code || authored == .code || exact.conditions.contains(where: \.vanished) {
                offers.named.append(.code)
            }
            return offers
        }
        let solution = exact.native?.kind == .solutions || exact.isSolve
        let matrix = exact.tree?.matrixRows != nil
        let integer = exact.isInteger && hasExactView(exact) && acceptsRadix(exact)
        let trivialInteger = isTrivialInteger(exact)
        let integerRow = integer && !trivialInteger
        let statistics = exact.native?.statistics == true
        let compactRealRow = exact.isDefiniteCalculus || statistics
        var forms: [AnswerForm] = if compactRealRow || matrix || solution {
            [.exact, .decimal, .latex]
        } else {
            integerRow ? AnswerForm.integer : AnswerForm.result
        }
        if let index = forms.firstIndex(of: .exact) { forms[index] = exactChoice(for: exact) }
        if exact.native?.offers.mixed == true, let index = forms.firstIndex(of: .fraction) {
            forms.insert(.mixed, at: index + 1)
        }
        var named: [AnswerForm] = []
        if denestable { named.append(.denested) }
        if let requested, requested.isPhaseView, acceptsPrecision(exact), exact.isReal,
           !exact.isQuantity, exact.tree != .number("0"), let phase = AnswerForm(idOrLegacyAlias: requested.rawValue) {
            named.append(phase)
        }
        if matrix, code != nil { named.append(.code) }
        if integer {
            if !compactRealRow || requested == .scientific || authored == .scientific {
                if exact.decimalDigitCount >= 16 { forms.append(.scientific) }
            }
            let alternatives: [AnswerForm] = [.hex, .binary] + (trivialInteger ? [] : [.factors])
            for form in alternatives where (compactRealRow || trivialInteger) &&
                (requested == form.id || authored == form) { named.append(form) }
            if !compactRealRow && !trivialInteger || requested == .octal || authored == .octal { named.append(.octal) }
            if exact.supportsRoman, !compactRealRow && !trivialInteger || requested == .roman || authored == .roman { named.append(.roman) }
            if (requested == .latex || authored == .latex), exact.tree != nil, !forms.contains(.latex) {
                named.append(.latex)
            }
            if (requested == .code || authored == .code), code != nil || exact.tree?.code(.python) != nil { named.append(.code) }
            if (requested == .decimal || authored == .decimal || automatic == .decimal), !forms.contains(.decimal) {
                named.append(.decimal)
            }
        } else if acceptsRadix(exact) {
            for form: AnswerForm in [.hex, .binary, .octal] where requested == form.id ||
                authored == form && exact.native?.offers.offersRadixFraction(form.id) == true {
                named.append(form)
            }
        }
        if compactRealRow, !integer, requested == .code || authored == .code, code != nil { named.append(.code) }
        if compactRealRow, exact.native?.kind == .rational, hasExactView(exact) {
            if requested == .fraction || authored == .fraction { named.append(.fraction) }
            if statistics, exact.native?.offers.mixed == true, requested == .mixed || authored == .mixed { named.append(.mixed) }
        }
        if exact.isReal, !exact.text.contains("∞"), !forms.contains(.scientific),
           requested == .scientific || authored == .scientific || automatic == .scientific { named.append(.scientific) }
        if exact.isReal, !exact.isQuantity, !exact.isSolve, !exact.text.contains("∞") {
            if requested == .percent || authored == .percent { named.append(.percent) }
            if requested == .engineering || authored == .engineering { named.append(.engineering) }
            if (exact.retainedFidelity == .exact || exact.native?.certifiableContinuedFraction == true) && !matrix && !solution &&
                (!exact.isInteger || requested == .continuedFraction || authored == .continuedFraction) {
                named.append(.continuedFraction)
            }
        }
        if authored == .factors, exact.isFactored, !forms.contains(.factors) { forms.append(.factors) }
        if let request = exact.radixRequest, request.form == .base, exact.message?.contains("needs") != true,
           exact.native?.offers.derivedInteger != true {
            let applicable = if case .base(let base) = request.parameter, !integer && !exact.isQuantity {
                exact.verifiedFractionRadix == base ||
                    exact.native?.offers.offersRadixFraction(base == 2 ? .binary : base == 8 ? .octal : base == 16 ? .hex : .base) == true
            } else { true }
            if applicable || requested == .base { named.append(.base) }
        }
        if exact.tree == nil { forms.removeAll { $0 == .latex || $0 == .code } }
        if code == nil { forms.removeAll { $0 == .code } }
        if !hasExactView(exact) {
            forms.removeAll { $0 == .exact }
        } else if !exact.hasDecimal && automatic != .decimal && authored != .decimal && requested != .decimal && !solution {
            forms.removeAll { $0 == .decimal }
        }
        if !exact.isInteger, !forms.isEmpty, !forms.contains(.decimal), requested == .decimal { named.append(.decimal) }
        if exact.native?.kind == .angle {
            let index = forms.firstIndex(of: .latex) ?? forms.endIndex
            forms.insert(contentsOf: [.radians, .degrees, .turns], at: index)
            if exact.native?.offers.dms == true, exact.native?.offers.dmsEquivalent != true || requested == .dms || exact.authoredForm == .dms {
                forms.insert(.dms, at: index + 3)
            }
        }
        if let family = exact.native?.offers.mixedFamily,
           exact.mixedUnits.map({ $0.family == family }) ?? true,
           requested == .mixedUnits || exact.authoredForm == .mixedUnits {
            forms.insert(.mixedUnits, at: forms.firstIndex(of: .latex) ?? forms.endIndex)
        }
        return FormOffers(row: forms, named: named, order: forms)
    }

    static func copy(_ text: String, tree: MathNode?, form: FormID, style: ExactCopy,
                     caretIsXOR: Bool, algebra: Bool, conditions: [Condition] = [],
                     approximation: Bool = false, searchRange: String? = nil, bracket: BracketScope? = nil,
                     solveAlternatives: [String] = [], partialSolve: Bool = false,
                     periodParameter: String? = nil, machineWord: MachineWord? = nil) -> String {
        let body = if form == .binaryWidth, let machineWord { machineWord.copy(text) }
            else { copyExpression(text, tree: tree, form: form, style: style, caretIsXOR: caretIsXOR, algebra: algebra) }
        let qualification: String
        if let bracket, form != .code {
            qualification = bracket.copySuffix(latex: form == .latex)
        } else if let searchRange, form != .code {
            qualification = form == .latex ? #" \quad (\text{searched } "# + searchRange + ")" : "  (searched " + searchRange + ")"
        } else if partialSolve {
            qualification = form == .latex ? #" \quad \text{(other solutions may exist)}"# : "  (other solutions may exist)"
        } else if let periodParameter {
            qualification = form == .latex ? #" \quad "# + periodParameter + #" \in \mathbb{Z}"# : "  (" + periodParameter + " ∈ ℤ)"
        } else { qualification = "" }
        let prefix = approximation && searchRange == nil && bracket == nil && form != .code && !body.contains("≈")
            ? form == .latex ? #"\approx "# : "≈ " : ""
        let branches = if solveAlternatives.isEmpty {
            ""
        } else if form == .latex {
            solveAlternatives.map {
                let math = $0.replacingOccurrences(of: "all ", with: #"\text{all }"#)
                    .replacingOccurrences(of: "no solutions", with: #"\text{no solutions}"#)
                    .replacingOccurrences(of: " if ", with: #"\text{ if }"#)
                    .replacingOccurrences(of: " and ", with: #"\text{ and }"#)
                    .replacingOccurrences(of: " ∈ ", with: #" \in "#)
                    .replacingOccurrences(of: "ℝ", with: #"\mathbb{R}"#)
                    .replacingOccurrences(of: "ℂ", with: #"\mathbb{C}"#)
                    .replacingOccurrences(of: "≠", with: #"\ne"#)
                    .replacingOccurrences(of: "−", with: "-")
                return #" \quad "# + math
            }.joined()
        } else {
            "\n" + solveAlternatives.joined(separator: "\n")
        }
        return prefix + body + qualification + AnswerForm.conditionSuffix(conditions, form: form) + branches
    }

    private static func copyExpression(_ text: String, tree: MathNode?, form: FormID, style: ExactCopy,
                                       caretIsXOR: Bool, algebra: Bool) -> String {
        if style == .plain, [.list, .pair, .tuple].contains(form) {
            return text.replacingOccurrences(of: "−", with: "-")
        }
        if form.isNumericRadix {
            return style == .unicode ? text : Radix.plainCopy(text)
        }
        if [.mixed, .engineering, .percent, .dms, .mixedUnits, .continuedFraction].contains(form) || form.isComplexView {
            return tree?.exactCopy(style, caretIsXOR: caretIsXOR) ?? text
        }
        if case .solutions = tree, form == .decimal {
            return tree?.exactCopy(style, caretIsXOR: caretIsXOR) ?? text
        }
        if case .closedSum = tree, form != .latex, form != .code { return tree?.exactCopy(style, caretIsXOR: caretIsXOR) ?? text }
        if case .lineFit = tree, form != .latex, form != .code { return tree?.exactCopy(style, caretIsXOR: caretIsXOR) ?? text }
        if (form == .series || form == .exact || form == .fraction || form == .coefficients || form.isAlgebra || form.isNamedRewrite || form.isAngleScale || form.isPhaseView ||
            form == .rref || form == .basis || form == .residues || form == .solutions || form == .augmentedRREF ||
            form == .intervals || form == .inequality),
            !text.hasPrefix("\"") {
            if form == .factored, !algebra, !caretIsXOR, tree?.hasFreeVariable != true, !text.hasSuffix("…") { return text }
            return tree?.exactCopy(style, caretIsXOR: caretIsXOR, quoteAlgebraSymbols: algebra) ?? text
        }
        guard form == .decimal else { return text }
        if let tree, tree.hasAngleConvention || tree.isEchelon || tree.matrixRows?.count == 1 {
            return tree.exactCopy(style, caretIsXOR: caretIsXOR) ?? text
        }
        return style == .unicode ? text : MathNode.plainRepetends(text)
    }
}
