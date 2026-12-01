import CQalc

enum FormID: String, Codable, CaseIterable, Sendable {
    case exact, fraction, mixed, decimal, percent, scientific, engineering
    case hex, binary, octal, base, roman
    case factored, expanded, combined, rectangular, polar, exponential
    case partialFractions = "partial-fractions"
    case longDivision = "long-division"
    case radians, degrees, turns
    case mixedUnits = "mixed-units"
    case boolean, number, rref, basis, solutions, congruence, pair, bezout, tuple, list, latex, code

    var label: String {
        switch self {
        case .partialFractions: "Partial fractions"
        case .longDivision: "Long division"
        case .mixedUnits: "Mixed units"
        case .boolean: "true/false"
        case .bezout: "Bézout"
        case .rref: "RREF"
        case .latex: "LaTeX"
        default: rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    var isAlgebra: Bool {
        switch self {
        case .factored, .expanded, .combined, .partialFractions, .longDivision: true
        default: false
        }
    }

    var nativeID: QalcFormID {
        switch self {
        case .decimal: QALC_FORM_DECIMAL
        case .hex: QALC_FORM_HEX
        case .binary: QALC_FORM_BINARY
        case .factored: QALC_FORM_FACTORED
        case .scientific: QALC_FORM_SCIENTIFIC
        case .base: QALC_FORM_BASE
        case .combined: QALC_FORM_COMBINED
        case .expanded: QALC_FORM_EXPANDED
        case .partialFractions: QALC_FORM_PARTIAL_FRACTIONS
        case .longDivision: QALC_FORM_LONG_DIVISION
        default: QALC_FORM_EXACT
        }
    }
}

struct FormRequest: Sendable, Equatable {
    enum Parameter: Sendable, Equatable {
        case base(Int), places(Int), significantFigures(Int), codeLanguage(CodeLanguage)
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
    case integer, rational, complex, polynomial, boolean, angle, quantity, matrix, solutions, other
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
        enum Kind: String, Codable, Sendable { case notEqual, nonzero }
        let kind: Kind
        var symbol: String? = nil
        var value: String? = nil
        var expression: String? = nil

        var divisor: String? {
            switch kind {
            case .nonzero: expression
            case .notEqual:
                if let symbol, let value { "'\(symbol)'-(\(value))" } else { nil }
            }
        }
    }

    var text: String
    var vanished: Bool
    var predicate: Predicate

    var spoken: String { text.replacingOccurrences(of: " ≠ ", with: " is not equal to ") }
}

struct Branch: Sendable, Equatable {
    let conditions: [Condition]
    let text: String
}

enum Coverage: Sendable, Equatable {
    case complete, conditional([Branch]), searched(String, String), provedEmpty, provedAll, partial

    enum Kind: String, Codable, Sendable {
        case complete, conditional, searched, partial
        case provedEmpty = "proved-empty"
        case provedAll = "proved-all"
    }

    var kind: Kind {
        switch self {
        case .complete: .complete
        case .conditional: .conditional
        case .searched: .searched
        case .provedEmpty: .provedEmpty
        case .provedAll: .provedAll
        case .partial: .partial
        }
    }

    static func from(_ native: NativeResultMetadata?, answer: String) -> Self? {
        switch native?.coverage {
        case .complete: .complete
        case .conditional: .conditional([Branch(conditions: native?.conditions ?? [], text: answer)])
        case .searched:
            if let lower = native?.searchLower, let upper = native?.searchUpper { .searched(lower, upper) }
            else { nil }
        case .provedEmpty: .provedEmpty
        case .provedAll: .provedAll
        case .partial: .partial
        case nil: nil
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
            info?.code != "form-not-applicable" && info?.code != "form-conflict"
    }
}

enum SelectionRule: String, Codable, Sendable {
    case canonical, explicit, fallback
}

struct Resolution: Sendable {
    var intent: LineIntent { sourceAnswer.intent }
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

    fileprivate let sourceAnswer: Answer
    fileprivate let input: EvaluationInput
    fileprivate var defaultView: RenderedView?
    fileprivate var availableForms: (row: [FormID], named: [FormID])
    fileprivate let defaultStatus: ResultStatus
}

struct Resolver: Sendable {
    private let engine: Engine
    init(engine: Engine = Engine()) {
        self.engine = engine
    }

    func evaluate(_ input: EvaluationInput) async -> Resolution {
        let answer = await engine.evaluateRetaining(input)
        let language = answer.codeLanguage ?? input.codeLanguage
        let requested = input.request ?? (answer.writtenForm ?? answer.typed?.id).map { FormRequest($0) }
        let status = Self.status(for: answer)
        let metadata = ResultMetadata(kind: answer.native?.kind ?? .other,
                                      retainedFidelity: answer.native?.retainedFidelity ?? .exact,
                                      conditions: answer.native?.conditions ?? [], coverage: Coverage.from(answer.native, answer: answer.text))
        let offersAnswer = status.validity == .valid && status.request == .completed && !answer.text.isEmpty
        let available = offersAnswer ? Self.offers(for: answer, code: Self.availableCode(for: answer, language: language)) : []
        let sourceForm = answer.polynomialForm?.id ?? (answer.baseTitle != nil && available.contains(.base) ? .base : .exact)
        let defaultView = offersAnswer
            ? Self.render(answer, as: sourceForm, in: input, metadata: metadata, original: answer, language: language) : nil
        var resolution = Resolution(value: answer.value, checkpoint: answer.checkpoint, metadata: metadata,
                                    requested: requested, selected: defaultView?.form, selectedBy: .canonical,
                                    rowForms: available.map(\.id), namedForms: [], view: defaultView,
                                    status: status, sourceAnswer: answer, input: input,
                                    defaultView: defaultView, availableForms: (available.map(\.id), []), defaultStatus: status)
        guard defaultView != nil else { return resolution }
        if answer.isReal && !answer.isPolynomial && answer.value != nil && !answer.text.contains("∞") {
            resolution.namedForms.append(.scientific)
        }
        if !answer.isPolynomial, !available.isEmpty { resolution.namedForms.append(.decimal) }
        if answer.isPolynomial, !answer.conditions.isEmpty, Self.availableCode(for: answer, language: language) != nil {
            resolution.namedForms.append(.code)
        }
        if answer.isInteger {
            if answer.tree != nil { resolution.namedForms.append(.latex) }
            if answer.tree?.code(language) != nil { resolution.namedForms.append(.code) }
        }
        resolution.namedForms.removeAll { resolution.rowForms.contains($0) }
        resolution.availableForms.named = resolution.namedForms

        if !resolution.rowForms.contains(sourceForm), let first = resolution.rowForms.first {
            resolution = await select(FormRequest(first), of: resolution, explicit: false)
            resolution.defaultView = resolution.view
        }
        if !answer.formConflict.isEmpty {
            resolution.selectedBy = .fallback
            let forms = answer.formConflict.map(\.rawValue).joined(separator: " or ")
            resolution.status.info = StatusInfo(code: "form-conflict", message: "Pick one: \(forms)")
            return resolution
        }
        if let requested { return await view(requested, of: resolution) }
        return resolution
    }

    func view(_ request: FormRequest, of resolution: Resolution) async -> Resolution {
        await select(request, of: resolution, explicit: true)
    }

    private func select(_ request: FormRequest, of resolution: Resolution, explicit: Bool) async -> Resolution {
        var next = resolution
        if explicit { next.requested = request }
        let form = request.form
        let source = resolution.sourceAnswer
        var language = source.codeLanguage ?? resolution.input.codeLanguage
        if case .codeLanguage(let requestedLanguage) = request.parameter { language = requestedLanguage }
        next.status = resolution.defaultStatus
        if Task.isCancelled {
            next.status = ResultStatus(request: .cancelled, info: StatusInfo(code: "cancelled", message: "Stopped"))
            return next
        }
        guard resolution.defaultView != nil else { return next }
        let offered = resolution.availableForms
        let eligible = offered.row.contains(form) || offered.named.contains(form)
        var shown: RenderedView?
        if eligible {
            if request.parameter == nil, form == resolution.defaultView?.form {
                shown = resolution.defaultView
            } else if form == .decimal, !source.isInteger, !source.hasDecimal, !source.approximate,
                      request.parameter == nil {
                shown = Self.render(source, as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if form == .latex, let tree = source.tree {
                let latex = source.visibleConditions.isEmpty ? tree.latex : AnswerForm.conditionedLatex(tree.latex)
                shown = Self.render(Answer(text: latex), as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if form == .code, let code = source.tree?.code(language) {
                shown = Self.render(Answer(text: code), as: form, in: resolution.input, metadata: resolution.metadata,
                                    original: source, language: language)
            } else if let value = resolution.value,
                      ![.base, .latex, .code].contains(form), source.isPolynomial || !form.isAlgebra || form == .factored {
                let formatted = await engine.format(request, value: value, math: resolution.input.math)
                let status = Self.status(for: formatted)
                if status.request != .completed || formatted.nativeStatus == QALC_STATUS_SIZE_LIMIT {
                    next.status = status
                    next.checkpoint = formatted.checkpoint
                    next.selectedBy = .fallback
                    return next
                }
                if status.validity == .valid && !formatted.text.isEmpty {
                    next.status.info = status.info ?? next.status.info
                    shown = Self.render(formatted, as: form, in: resolution.input, metadata: resolution.metadata,
                                        original: source, language: language)
                }
            }
        }
        if Task.isCancelled {
            next.status = ResultStatus(request: .cancelled, info: StatusInfo(code: "cancelled", message: "Stopped"))
            return next
        }
        guard let shown else {
            next.rowForms = offered.row
            next.namedForms = offered.named
            next.view = resolution.defaultView
            next.selected = next.view?.form
            next.selectedBy = .fallback
            next.status.info = StatusInfo(code: "form-not-applicable", message: Self.unavailable(form, source: source, language: language))
            return next
        }
        next.view = shown
        next.selected = form
        next.selectedBy = explicit ? .explicit : .canonical
        next.rowForms = offered.row
        next.namedForms = offered.named
        // The current bar admits these shortcuts when explicitly requested.
        if explicit, offered.named.contains(form) {
            let before = form == .decimal && !source.isInteger
                ? next.rowForms.firstIndex(where: { $0 == .latex || $0 == .code }) : nil
            next.rowForms.insert(form, at: before ?? next.rowForms.endIndex)
            next.namedForms.removeAll { $0 == form }
        }
        return next
    }

    private static func render(_ answer: Answer, as form: FormID, in input: EvaluationInput,
                               metadata: ResultMetadata, original: Answer, language: CodeLanguage) -> RenderedView {
        let fidelity = if form == .latex || form == .code {
            original.native?.displayFidelity ?? metadata.retainedFidelity
        } else if metadata.retainedFidelity == .estimate {
            Fidelity.estimate
        } else {
            answer.native?.displayFidelity ?? metadata.retainedFidelity
        }
        let tree = form == .latex || form == .code ? original.tree : answer.tree
        let conditions = (answer.native?.conditions ?? metadata.conditions).filter { form == .code || $0.vanished }
        return RenderedView(form: form, text: answer.text, tree: tree, displayFidelity: fidelity,
                            visibleConditions: conditions,
                            copyText: copy(answer.text, tree: tree, form: form, style: input.copyStyle,
                                           caretIsXOR: input.math.caretIsXOR, algebra: original.isPolynomial,
                                           conditions: conditions, estimate: original.isEstimate, searchRange: original.searchRange),
                            latex: tree?.latex, code: availableCode(for: original, language: language) ??
                                ((form == .code) ? answer.text : nil))
    }

    private static func status(for answer: Answer) -> ResultStatus {
        let message = answer.message
        let info: StatusInfo?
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
        case QALC_STATUS_UNDEFINED:
            return ResultStatus(validity: .undefined, info: StatusInfo(code: "undefined", message: message ?? "Undefined"))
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
            let proof = message ?? answer.text
            info = proof.hasPrefix("Complex roots for ")
                ? StatusInfo(code: "proved-empty", message: "No real solutions", action: "Show complex solutions")
                : StatusInfo(code: "proved-empty", message: proof)
        } else if answer.native?.coverage == .provedAll {
            info = StatusInfo(code: "proved-all", message: message ?? answer.text)
        } else if answer.isError || answer.text.isEmpty {
            return ResultStatus(validity: .invalidInput,
                                info: StatusInfo(code: "invalid-input", message: message ?? "No answer"))
        } else {
            info = message.map { StatusInfo(code: nil, message: $0) }
        }
        return ResultStatus(info: info)
    }

    private static func unavailable(_ form: FormID, source: Answer, language: CodeLanguage) -> String {
        let plainNumber = !source.isQuantity && !source.isSolve && source.tree?.isVector != true
        return switch form {
        case .hex where !plainNumber, .binary where !plainNumber:
            "\(form.label) needs a plain number"
        case .hex, .binary, .factored:
            "\(form.label) needs a whole number"
        case .scientific:
            "Scientific needs a real number"
        case .latex:
            "This answer has no LaTeX form"
        case .code:
            "This answer has no \(language.rawValue) form"
        case .longDivision, .partialFractions, .combined, .expanded:
            "\(form.label) needs an eligible algebraic expression"
        default:
            "\(form.label) does not apply to this answer"
        }
    }

    static func availableCode(for answer: Answer, language: CodeLanguage) -> String? {
        answer.codeViews[language]
    }

    /// Keep the existing forms and order until the forms row migrates to the typed resolver.
    static func offers(for exact: Answer, code: String?) -> [AnswerForm] {
        let interval = Engine.signposts.beginInterval("Form eligibility", id: Engine.signposts.makeSignpostID())
        defer { Engine.signposts.endInterval("Form eligibility", interval) }
        if case .plot = exact.tree { return [] }
        if exact.isPolynomial {
            if case .text? = exact.tree { return [.exact] }
            let forms = (exact.polynomialForms.isEmpty ? [.exact] : exact.polynomialForms) + [.latex]
            return exact.typed == .code && code != nil ? forms + [.code] : forms
        }
        var forms = exact.isInteger ? AnswerForm.integer : AnswerForm.result
        if exact.isReal && (exact.typed == .scientific || exact.decimalDigitCount >= 16) { forms.append(.scientific) }
        if exact.isInteger, let typed = exact.typed, typed.isCode || typed == .decimal { forms.append(typed) }
        if exact.typed == .factors, exact.isFactored, !forms.contains(.factors) { forms.append(.factors) }
        if exact.typed == .base, exact.baseTitle != nil, exact.message?.contains("needs") != true { forms.append(.base) }
        if exact.tree == nil { forms.removeAll { $0 == .latex || $0 == .code } }
        if code == nil { forms.removeAll { $0 == .code } }
        if exact.approximate, exact.note != nil {
            forms.removeAll { $0 == .exact }
        } else if !exact.hasDecimal && exact.typed != .decimal {
            forms.removeAll { $0 == .decimal }
        }
        return forms
    }

    static func copy(_ text: String, tree: MathNode?, form: FormID, style: ExactCopy,
                     caretIsXOR: Bool, algebra: Bool, conditions: [Condition] = [],
                     estimate: Bool = false, searchRange: String? = nil) -> String {
        let body = copyExpression(text, tree: tree, form: form, style: style, caretIsXOR: caretIsXOR, algebra: algebra)
        let qualification: String
        if let searchRange, form != .code {
            qualification = form == .latex ? #" \quad (\text{searched } "# + searchRange + ")" : "  (searched " + searchRange + ")"
        } else { qualification = "" }
        let prefix = estimate && searchRange == nil && form != .code && !body.contains("≈")
            ? form == .latex ? #"\approx "# : "≈ " : ""
        return prefix + body + qualification + AnswerForm.conditionSuffix(conditions, form: form)
    }

    private static func copyExpression(_ text: String, tree: MathNode?, form: FormID, style: ExactCopy,
                                       caretIsXOR: Bool, algebra: Bool) -> String {
        if (form == .exact || form.isAlgebra), !text.hasPrefix("\"") {
            if form == .factored, !algebra, !caretIsXOR { return text }
            return tree?.exactCopy(style, caretIsXOR: caretIsXOR, quoteAlgebraSymbols: algebra) ?? text
        }
        guard form == .decimal else { return text }
        if let tree, tree.hasAngleConvention { return tree.exactCopy(style, caretIsXOR: caretIsXOR) ?? text }
        return text.replacing(/¯([0-9]+)/) { "(\($0.1))" }
    }
}
