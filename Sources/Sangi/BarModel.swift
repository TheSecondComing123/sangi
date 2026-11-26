import AppKit
import Accessibility
import Observation
import OSLog
import SwiftUI

struct RecentEntry: Codable, Identifiable {
    let id: UUID
    let input: String
    let text: String
    let approximate: Bool
    let tree: MathNode?
    let logReading: String?

    @MainActor var spoken: String {
        let value = Answer(text: text, approximate: approximate, tree: tree).spoken
        switch tree {
        case .solutions, .interval, .plot: return value
        default: return approximate ? value : "equals " + value
        }
    }

    init(_ input: String, _ answer: Answer) {
        id = UUID()
        self.input = input
        text = answer.text
        approximate = answer.approximate
        tree = answer.tree
        logReading = answer.logReading
    }
}

@MainActor
@Observable
final class BarModel {
    var input = "" {
        didSet {
            guard input != oldValue else { return }
            leavingEmpty = oldValue.isEmpty
            dismissRecentSelection()
            completionChoice = .automatic
            submitWhenEvaluated = false
            evaluate()
            refreshTargets()
        }
    }
    private(set) var answer = ""        // what ⌘C copies, in the form shown
    /// What the bar draws. The previous result is held until the new one lands (at most 150 ms), and Recent stays
    /// after the first key, so the bar resizes once instead of collapsing and regrowing on every keystroke.
    struct Shown { var answer = "", approximate = false, tree: MathNode?, form = AnswerForm.exact, forms: [AnswerForm] = [], long: String? }
    private(set) var held: Shown?
    private(set) var leavingEmpty = false
    var shown: Shown { held ?? Shown(answer: answer, approximate: approximate, tree: tree, form: shownForm, forms: forms) }
    private(set) var approximate = false
    private(set) var tree: MathNode?    // nil for LaTeX and Code, which are shown as source
    private(set) var shownForm = AnswerForm.exact
    private(set) var forms: [AnswerForm] = []
    var status: Status? {
        switch evaluationStatus {
        case .error?, .warning?: return statusInput == input ? evaluationStatus : nil
        default: return evaluationStatus
        }
    }
    var diagnostic: InputDiagnostic? { statusInput == input && status != nil ? evaluationDiagnostic : nil }
    var logReading: String? { exact?.logReading }
    private(set) var copied = false

    private var exact: Answer?
    private var lastGood: (answer: Answer, form: AnswerForm)?
    private var scope = SessionScope()
    private var pendingDefinitions: [SessionScope.Definition]?
    private var presentedInput: String?
    private var requestedForm = AnswerForm.exact
    private let engine = Engine()
    private let defaults: UserDefaults?

    var math: MathOptions {
        didSet {
            guard math != oldValue else { return }
            math.save(to: defaults)
            var previous = oldValue
            previous.decimalPlaces = math.decimalPlaces
            if previous != math {
                clear()
                lastGood = nil
                evaluationStatus = nil
                examples = []
                libraryExamples = [:]
                helpExamples = [:]
                requestedTargetQuery = nil
                refreshTargets()
            } else if canKeepGoing { return }
            evaluate()
        }
    }

    var exactCopy: ExactCopy {
        didSet { defaults?.set(exactCopy.rawValue, forKey: "exactCopy") }
    }
    var codeLanguage: CodeLanguage {
        didSet {
            guard codeLanguage != oldValue else { return }
            defaults?.set(codeLanguage.rawValue, forKey: "codeLanguage")
            if !canKeepGoing { evaluate() }
        }
    }
    var textSize: BarTextSize {
        didSet { defaults?.set(textSize.rawValue, forKey: "textSize") }
    }
    var helpIsOpen = false
    private(set) var helpExamples: [String: Answer] = [:]

    func loadHelpExamples() async {
        guard helpExamples.isEmpty else { return }
        let options = math
        var examples: [String: Answer] = [:]
        for source in HelpView.actions {
            let typed = HelpView.spelling(source, caretIsXOR: options.caretIsXOR)
            let answer = await engine.evaluate(typed, math: options)
            guard !Task.isCancelled else { return }
            if let form = answer.typed, form != .exact {
                examples[source] = await engine.evaluate(typed, form: form, math: options)
            } else {
                examples[source] = answer
            }
            guard !Task.isCancelled else { return }
        }
        if options == math { helpExamples = examples }
    }

    var spokenAnswer: String {
        if let summary = answerTooLarge { return summary }
        var spoken = shownAnswer
        if shownForm.isCode { spoken.tree = exact?.tree ?? lastGood?.answer.tree }
        return spoken.spoken
    }

    private var shownLanguage: CodeLanguage { exact?.codeLanguage ?? codeLanguage }
    private var evaluation: Task<Void, Never>?
    private var progress: Task<Void, Never>?
    private var copyReset: Task<Void, Never>?
    private var typedForm: AnswerForm?
    private var checkpoint: EngineValue?
    private var submitWhenEvaluated = false
    private var evaluationStatus: Status?
    private var evaluationDiagnostic: InputDiagnostic?
    private var statusInput: String?
    @ObservationIgnored var editField: ((NSRange?, String, (NSRange) -> Bool) -> Bool)?
    @ObservationIgnored var hideCaret: ((Bool) -> Void)?
    var isComposing = false
    var variables: [SessionScope.Definition] { scope.definitions }
    var inputSelection: TextSelection? {
        didSet {
            guard inputSelection != oldValue else { return }
            if completionChoice != .dismissed { completionChoice = .automatic }
            refreshTargets()
        }
    }

    private enum CompletionChoice: Equatable {
        case automatic, selected(Int), dismissed
    }
    private var completionChoice: CompletionChoice = .automatic
    private var targetRequest: Task<Void, Never>?
    private var requestedTargetQuery: Completion?
    private var unitTargets: [Suggestion] = []
    private var libraryExamples: [String: Answer] = [:]

    #if DEBUG
    var e2eClipboard: E2E.Clipboard?
    private(set) var e2eSuggestionAnnouncement: String?

    func resetScope() { scope = SessionScope() }

    func waitForEvaluation() async {
        await evaluation?.value
    }
    #endif

    static let recentLimit = 500
    private static let log = Logger(subsystem: "Sangi", category: "Recent")
    private let recentFile: URL?
    private var history = History()
    private var examples: [RecentEntry] = []
    private(set) var recentSelection: Int?

    private struct History: Codable {
        var keepRecent = true
        var entries: [RecentEntry] = []
    }

    init(recentFile: URL? = nil, defaults: UserDefaults? = nil) {
        self.recentFile = recentFile
        self.defaults = defaults
        math = MathOptions(defaults: defaults)
        exactCopy = defaults?.string(forKey: "exactCopy").flatMap(ExactCopy.init(rawValue:)) ?? .plain
        codeLanguage = defaults?.string(forKey: "codeLanguage").flatMap(CodeLanguage.init(rawValue:)) ?? .python
        textSize = defaults.flatMap { BarTextSize(rawValue: $0.integer(forKey: "textSize")) } ?? .standard
        guard let recentFile else { return }
        do {
            history = try JSONDecoder().decode(History.self, from: Data(contentsOf: recentFile))
            history.entries = Array(history.entries.prefix(Self.recentLimit))
        } catch CocoaError.fileReadNoSuchFile {
            // The file is created when Recent first changes.
        } catch {
            Self.log.error("Could not read Recent: \(error.localizedDescription, privacy: .public)")
        }
    }

    var recent: [RecentEntry] { history.entries }
    var recentRows: [RecentEntry] { recent.isEmpty ? examples : recent }
    var chosenRecent: RecentEntry? {
        let rows = recentRows
        guard let recentSelection, rows.indices.contains(recentSelection) else { return nil }
        return rows[recentSelection]
    }

    private var selection: Range<String.Index> {
        if case .selection(let range)? = inputSelection?.indices, range.upperBound <= input.endIndex {
            return range
        }
        return input.endIndex..<input.endIndex
    }

    var isAppending: Bool { selection.lowerBound == input.endIndex }

    func discardPreviousAnswer() { lastGood = nil }

    @discardableResult
    private func replaceInput(_ range: Range<String.Index>? = nil, with replacement: String,
                              beforeEdit: () -> Bool = { true }) -> Bool {
        editField?(range.map { NSRange($0, in: input) }, replacement) { actualRange in
            guard beforeEdit() else { return false }
            if actualRange.length == input.utf16.count { discardPreviousAnswer() }
            return true
        } ?? false
    }

    func insertVariable(_ name: String) {
        replaceInput(with: name)
    }

    @discardableResult
    func applyFix() -> Bool {
        if let checkpoint {
            evaluate(resuming: checkpoint)
            return true
        }
        guard let fix = diagnostic?.fix, let range = Range(fix.range, in: input) else { return false }
        return replaceInput(range, with: fix.replacement)
    }

    var canKeepGoing: Bool { checkpoint != nil }
    private(set) var partialDigits: String?

    var argumentHint: ArgumentHint? {
        guard completionChoice != .dismissed else { return nil }
        return Completion.hint(in: input[..<selection.lowerBound])
    }

    private var completion: Completion? {
        guard completionChoice != .dismissed, selection.lowerBound == input.endIndex, argumentHint == nil else { return nil }
        return Completion.atEnd(of: input)
    }

    private var isDraftPrefix: Bool {
        guard let completion, !completion.prefix.isEmpty, !completionRows.isEmpty,
              !scope.definitions.contains(where: { $0.name == completion.prefix }) else { return false }
        switch completion {
        case .word(let prefix):
            return input == prefix && LibraryEntry.byName[prefix.lowercased()] == nil && !Reading.isForm(prefix[...])
                && !["i", "e", "π", "x", "y", "z"].contains(prefix)
                && !UnitChoice.choices.contains { $0.symbol == prefix }
                && completionRows.contains {
                    switch $0 {
                    case .library, .variable: true
                    default: false
                    }
                }
        case .unit(let prefix):
            return input.dropLast(prefix.count).wholeMatch(of: /\s*[+−-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+−-]?\d+)?\s+/) != nil
        case .target:
            return false
        }
    }

    var targetQuery: Completion? {
        if case .target? = completion { return completion }
        return nil
    }

    var suggestions: [Suggestion] {
        if case .word? = completion, !isUnfinished, status?.isError != true { return [] }
        return completionRows
    }

    private var completionRows: [Suggestion] {
        switch completion {
        case .word(let prefix)?:
            if scope.definitions.contains(where: { $0.name == prefix }) || prefix == "ans" && scope.ans != nil { return [] }
            return Completion.word(prefix).words(in: input, recent: recent, variables: variables)
        case .unit(let prefix)?: return Completion.unit(prefix).unitMatches.prefix(5).map { .unit($0, nil) }
        case .target?:
            return unitTargets
        case nil: return []
        }
    }

    var highlightedSuggestion: Suggestion? {
        highlighted(in: suggestions)
    }

    private func highlighted(in rows: [Suggestion]) -> Suggestion? {
        rows.isEmpty ? nil : rows[min(suggestionIndex, rows.count - 1)]
    }

    private var suggestionIndex: Int {
        if case .selected(let index) = completionChoice { return index }
        return 0
    }

    var isUnfinished: Bool {
        if statusInput == input {
            switch evaluationStatus {
            case .error?, .warning?: return false
            default: break
            }
        }
        if let (start, end) = Reading.percentChange(in: input), start.isEmpty || end.isEmpty { return true }
        guard argumentHint == nil else { return false }
        if pendingConversionSource != nil || Reading.isIncompleteNumber(input) || Reading.openMatrix(input)
            || Reading.isBareDerivative(Reading.assignment(in: input)?.source ?? input) { return true }
        guard let completion, let row = highlighted(in: completionRows), suggestionEdit(row) != nil else { return false }
        if case .unit(let prefix) = completion {
            guard !prefix.isEmpty else { return false }
            // The engine can echo an incomplete unit such as 5 k as a coefficient times a variable.
            if case .multiply(let factors)? = exact?.tree, factors.count == 2,
               case .number = factors[0], case .variable(prefix) = factors[1] { return true }
        }
        return presentedInput != input || input.trimmingCharacters(in: .whitespaces) == completion.prefix
    }

    func announceSuggestion() {
        guard let row = highlightedSuggestion else { return }
        let text = row.announcement
        #if DEBUG
        if E2E.enabled { e2eSuggestionAnnouncement = text }
        #endif
        AccessibilityNotification.Announcement(text).post()
    }

    var ghost: String {
        guard isUnfinished, let completion, let highlightedSuggestion else { return "" }
        return highlightedSuggestion.ghost(after: completion.prefix)
    }

    var completionPrefix: String { completion?.prefix ?? "" }

    var exampleExpression: String? {
        if case .library(let entry)? = highlightedSuggestion { return entry.example }
        return nil
    }

    var exampleAnswer: Answer? {
        switch highlightedSuggestion {
        case .library(let entry)?: return libraryExamples[entry.example]
        case .unit(_, let answer)?: return answer
        default: return nil
        }
    }

    private func refreshTargets() {
        let query = targetQuery
        guard query != requestedTargetQuery else { return }
        requestedTargetQuery = query
        targetRequest?.cancel()
        unitTargets = []
        guard let query else { return }
        targetRequest = Task {
            let rows = await query.targets(using: engine, math: math)
            if !Task.isCancelled { unitTargets = rows }
        }
    }

    func loadExample(_ expression: String) async {
        guard libraryExamples[expression] == nil else { return }
        let options = math
        let answer = await engine.evaluate(expression, math: options)
        if !Task.isCancelled, !answer.stopped, options == math { libraryExamples[expression] = answer }
    }

    func moveSuggestion(by step: Int) -> Bool {
        let count = suggestions.count
        guard count > 0 else { return false }
        completionChoice = .selected(min(max(suggestionIndex + step, 0), count - 1))
        return true
    }

    private func suggestionEdit(_ row: Suggestion) -> String? {
        guard let completion else { return nil }
        let updated = row.edit(input, prefix: completion.prefix)
        return updated == input ? nil : updated
    }

    @discardableResult
    func acceptSuggestion(_ suggestion: Suggestion? = nil) -> Bool {
        // A finished line such as `3 + 4 ` keeps ⇥ for forms until a row is picked with ↑↓.
        guard suggestion != nil || isUnfinished || completionChoice != .automatic else { return false }
        guard let row = suggestion ?? highlightedSuggestion, let updated = suggestionEdit(row) else { return false }
        guard replaceInput(input.startIndex..<input.endIndex, with: updated) else { return false }
        if case .recent = row { dismissSuggestions() }
        return true
    }

    var keepRecent: Bool {
        get { history.keepRecent }
        set {
            guard newValue != keepRecent else { return }
            var updated = history
            updated.keepRecent = newValue
            saveHistory(updated)
        }
    }

    func loadExamples() async {
        guard recent.isEmpty, examples.isEmpty else { return }
        var rows: [RecentEntry] = []
        let options = math
        let power = options.caretIsXOR ? "**" : "^"
        let long = "2" + power + "200"
        for expression in ["sqrt(8) + 1/3", long, "factor(360)", "5 km/h to m/s", "isprime(10" + power + "9 + 7)"] {
            let answer = await engine.evaluate(expression, form: expression == long ? .scientific : .exact, math: options)
            guard !Task.isCancelled, options == math else { return }
            rows.append(RecentEntry(expression, answer))
        }
        if examples.isEmpty { examples = rows }
    }

    func moveRecent(by step: Int) -> Bool {
        guard input.isEmpty, !recentRows.isEmpty else { return false }
        let last = recentRows.count - 1
        recentSelection = recentSelection.map { min(max($0 + step, 0), last) } ?? (step > 0 ? 0 : last)
        return true
    }

    func dismissRecentSelection() { recentSelection = nil }

    func reuse(_ row: RecentEntry) { replaceInput(input.startIndex..<input.endIndex, with: row.input) }

    func removeChosenRecent() -> Bool {
        guard input.isEmpty, let index = recentSelection, !recent.isEmpty else { return false }
        var updated = history
        updated.entries.remove(at: index)
        if saveHistory(updated) {
            recentSelection = recent.isEmpty ? nil : min(index, recent.count - 1)
        }
        return true
    }

    func clearRecent() {
        guard !recent.isEmpty else { return }
        var updated = history
        updated.entries.removeAll()
        if saveHistory(updated) { dismissRecentSelection() }
    }

    @discardableResult
    private func saveHistory(_ updated: History) -> Bool {
        do {
            if let recentFile {
                try FileManager.default.createDirectory(at: recentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(updated).write(to: recentFile, options: .atomic)
            }
            history = updated
            return true
        } catch {
            Self.log.error("Could not save Recent: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func submit() {
        if case .selected = completionChoice, let row = highlightedSuggestion {
            if case .recent(let entry) = row { reuse(entry) } else { acceptSuggestion(row) }
        } else if let chosenRecent {
            reuse(chosenRecent)
        } else if pendingConversionSource == nil, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if input == presentedInput, exact != nil { keepAndClear(shownAnswer) }
            else { submitWhenEvaluated = true }
        }
    }

    /// Recent keeps what you saw: 255 to hex keeps 0xFF.
    private var shownAnswer: Answer {
        if let summary = answerTooLarge { return Answer(text: summary) }
        return Answer(text: answer, approximate: approximate, tree: tree, logReading: logReading)
    }

    private func keepAndClear(_ answer: Answer) {
        let submitted = input
        replaceInput(input.startIndex..<input.endIndex, with: "") {
            guard input == submitted else { return false }
            if keepRecent, recent.first?.input != input {
                var updated = history
                updated.entries.insert(RecentEntry(input, answer), at: 0)
                if updated.entries.count > Self.recentLimit { updated.entries.removeLast() }
                guard saveHistory(updated) else { return false }
            }
            if let pendingDefinitions { scope.definitions = pendingDefinitions }
            scope.ans = exact?.value
            return true
        }
    }

    var isFactoring: Bool { requestedForm == .factors || Reading(input).factor }

    /// The forms on offer, with a fixed order per kind and an eligible requested form appended.
    private static func forms(for exact: Answer, code: String?) -> [AnswerForm] {
        if case .plot = exact.tree { return [] }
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

    func title(for form: AnswerForm) -> String { form == .base ? exact?.baseTitle ?? form.title : form.title }

    /// A plain number to wrap at its digit groups, or code to wrap anywhere; nil for typeset answers.
    var longText: String? {
        if let held { return held.long }
        if shownForm.isCode { return answer }
        if case .text(let numeral)? = tree, exact?.isInteger == true { return numeral }
        if case .number(let v)? = tree, !v.contains("/"), !v.contains("¯"),
           v.wholeMatch(of: /[−-]?[\d.]+[Ee][+−-]?\d+/) == nil { return MathView.grouped(v) }
        return nil
    }

    /// The one quiet fact on the right of the forms line.
    var note: String? {
        if answerTooLarge != nil { return nil }
        if !shownForm.isCode, let note = exact?.note, !(shownForm == .decimal && note.hasPrefix("≈ ")) {
            return MathView.grouped(lastGood?.answer.note ?? note)
        }
        if logReading == "log₁₀", shownForm == .exact { return "ln for natural log" }
        return switch shownForm {
        case .code: "in \(shownLanguage.rawValue)"
        case .exact:
            if let digits = exact?.decimalDigitCount, digits >= 16 { MathView.grouped("\(digits)") + " digits" } else { nil }
        case .factors:
            tree.flatMap(Self.divisors).map { count in
                if count == 2, let first = exact?.text.first, first != "−", first != "-" { return "prime" }
                return MathView.grouped("\(count)") + (count == 1 ? " divisor" : " divisors")
            }
        default: nil
        }
    }

    var answerTooLarge: String? {
        let digits = exact?.decimalDigitCount ?? lastGood?.answer.decimalDigitCount ?? 0
        return Self.largeAnswerSummary(answer, digits: digits)
    }

    static func largeAnswerSummary(_ text: String, digits: Int) -> String? {
        guard digits > 20_000, text.utf8.count > 20_000 else { return nil }
        return "Too large to show · \(MathView.grouped(String(digits))) digits"
    }

    var plot: [PlotSeries]? {
        if case .plot(let curves) = tree { return curves }
        return nil
    }

    func warmUp() {
        Task { _ = await engine.evaluate("0") }   // loads libqalculate's definitions before the first keystroke
    }

    private var pendingConversionSource: String? { Reading.pendingConversionSource(in: input) }

    /// Re-evaluates on every edit; a newer edit cancels the one still running.
    func evaluate(resuming: EngineValue? = nil) {
        evaluation?.cancel()
        progress?.cancel()
        checkpoint = nil
        let typed = input
        let options = math
        let expression = pendingConversionSource ?? typed
        let assignment = Reading.assignment(in: expression)
        let source = assignment?.source ?? expression
        let end = source.last { !$0.isWhitespace }
        if expression != presentedInput {
            if held == nil, !answer.isEmpty, plot == nil, answerTooLarge == nil {
                var snapshot = shown
                snapshot.long = longText
                held = snapshot
            }
            clear()
        }
        guard let end else {
            release()
            clear()
            if expression.allSatisfy(\.isWhitespace) { lastGood = nil }
            requestedForm = .exact
            typedForm = nil
            evaluationStatus = nil
            return
        }
        // A standalone completion prefix has no finished expression to validate yet.
        if isDraftPrefix {
            release()
            evaluationStatus = nil
            submitWhenEvaluated = false
            return
        }
        // Leave an empty argument slot quiet while its hint is open. Engine checks actual arguments.
        if "(,[".contains(end), completionChoice != .dismissed, Completion.hint(in: expression[...]) != nil {
            release()
            evaluationStatus = nil
            submitWhenEvaluated = false
            return
        }

        switch evaluationStatus {
        case .working?, .stopped?: evaluationStatus = nil
        default: break
        }
        let started = ContinuousClock.now
        let progress = Task {
            try? await Task.sleep(until: started + .milliseconds(150), clock: .continuous)
            guard !Task.isCancelled, input == typed else { return }
            release()
            evaluationStatus = .working
        }
        self.progress = progress
        evaluation = Task {
            defer {
                progress.cancel()
                if !Task.isCancelled { release() }
            }
            guard !Task.isCancelled else { return }
            let exact: Answer
            let bindings = scope.bindings
            if expression == presentedInput, let existing = self.exact { exact = existing }
            else if assignment?.name == "ans" {
                exact = Answer(text: "", isError: true, message: "ans is reserved for the last result")
            } else {
                exact = await engine.evaluate(source, bindings: bindings, captureValue: true, defining: assignment?.name,
                                              diagnosticInput: typed, canonical: true, resuming: resuming, math: options)
            }
            guard !Task.isCancelled, input == typed else { return }
            if exact.stopped { return halt(exact, source: expression) }
            if exact.unfinished {
                submitWhenEvaluated = false
                return await say(nil)
            }
            var next = exact.message.flatMap { Status.from($0, isError: exact.isError, input: typed) }
            var diagnostic = exact.diagnostic
            if next?.isError == true || exact.text.isEmpty {
                submitWhenEvaluated = false
                restoreLastGood()
                progress.cancel()
                return await say(next, diagnostic)
            }
            if let assignment, expression == typed, expression != presentedInput {
                let updated = await scope.updating(assignment.name, source: assignment.source, answer: exact, using: engine, math: options)
                guard !Task.isCancelled, input == typed else { return }
                guard let updated else {
                    submitWhenEvaluated = false
                    restoreLastGood()
                    progress.cancel()
                    return await say(.error(AttributedString("This definition cannot update its dependents")))
                }
                pendingDefinitions = updated
            }
            if exact.typed != typedForm {
                if let typed = exact.typed { requestedForm = typed }
                else if typedForm == requestedForm { requestedForm = .exact }
                typedForm = exact.typed
            }
            let language = exact.codeLanguage ?? codeLanguage
            let code = exact.tree?.code(language)
            let available = Self.forms(for: exact, code: code)
            let selected = available.contains(requestedForm) ? requestedForm : available.first ?? .exact
            if selected != requestedForm, exact.typed == requestedForm, requestedForm != .decimal, next == nil {
                let plainNumber = !exact.isQuantity && !exact.isSolve && exact.tree?.isVector != true
                let message = switch requestedForm {
                case .scientific: "Scientific needs a real number"
                case .code: "This answer has no \(language.rawValue) form"
                case .latex: "This answer has no LaTeX form"
                case .hex where !plainNumber, .binary where !plainNumber:
                    "\(requestedForm.title) needs a plain number"
                default: "\(requestedForm.title) needs a whole number"
                }
                next = .warning(AttributedString(message))
            }

            var shown = exact
            switch selected {
            case .exact: break
            case .decimal where !exact.hasDecimal && !exact.approximate: break
            case .latex: shown = Answer(text: exact.tree?.latex ?? exact.text, approximate: exact.approximate)
            case .code: shown = Answer(text: code ?? exact.text, approximate: exact.approximate)
            case let other:
                var formSource = source
                // Keep the value the user saw, including a sample from rand().
                var formBindings = bindings
                if case .number(let numeral)? = exact.tree {
                    if other == .decimal, exact.approximate, exact.note == nil, let value = exact.value {
                        formSource = "sangiDecimalValue"
                        formBindings = [formSource: value]
                    }
                    if (exact.isInteger || other == .scientific && exact.approximate), other != .base { formSource = numeral }
                }
                shown = await engine.evaluate(formSource, form: other, bindings: formBindings, captureValue: other == .factors,
                                              diagnosticInput: typed, resuming: resuming, math: options)
                guard !Task.isCancelled, input == typed else { return }
                if shown.stopped { return halt(shown, source: expression) }
                if let message = shown.message, let status = Status.from(message, isError: shown.isError, input: typed) {
                    next = status
                    diagnostic = shown.diagnostic
                }
                if next?.isError == true || shown.text.isEmpty {
                    submitWhenEvaluated = false
                    restoreLastGood()
                    progress.cancel()
                    return await say(next, diagnostic)
                }
            }
            if shownForm != selected || answer != shown.text { copied = false }
            self.exact = exact
            presentedInput = expression
            shownForm = selected
            forms = available
            answer = shown.text
            approximate = shown.approximate
            tree = shown.tree
            lastGood = (shown, selected)
            progress.cancel()
            release()
            if submitWhenEvaluated, typed == expression {
                submitWhenEvaluated = false
                keepAndClear(shownAnswer)
                if input != typed { return }
            }
            await say(next, diagnostic)
        }
    }

    /// ⌘. stops slow work.
    func stop() -> Bool {
        guard status == .working else { return false }
        evaluation?.cancel()
        progress?.cancel()
        submitWhenEvaluated = false
        clear()
        evaluationStatus = .stopped("Stopped")
        return true
    }

    private func halt(_ partial: Answer, source: String) {
        submitWhenEvaluated = false
        clear()
        checkpoint = partial.resumable ? partial.value : nil
        partialDigits = partial.note
        answer = partial.text
        approximate = partial.approximate
        tree = partial.tree
        presentedInput = source
        evaluationStatus = .stopped(Status.timeout(remainingDigits: partial.note))
    }

    private func release() {
        held = nil
        leavingEmpty = false
    }

    private func clear() {
        exact = nil
        pendingDefinitions = nil
        presentedInput = nil
        answer = ""
        shownForm = .exact
        forms = []
        approximate = false
        tree = nil
        copied = false
    }

    private func restoreLastGood() {
        clear()
        if lastGood == nil { release() }
        if let lastGood {
            answer = lastGood.answer.text
            approximate = lastGood.answer.approximate
            tree = lastGood.answer.tree
            shownForm = lastGood.form
        }
    }

    /// A new message waits a quarter second, so half-typed input doesn't flash; one already showing updates at once.
    private func say(_ next: Status?, _ diagnostic: InputDiagnostic? = nil) async {
        switch evaluationStatus {
        case .error?, .warning?:
            statusInput = input
            evaluationDiagnostic = diagnostic
            evaluationStatus = next
        default:
            evaluationStatus = nil
            guard next != nil else { return }
            let expression = input
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled, input == expression {
                statusInput = expression
                evaluationDiagnostic = diagnostic
                evaluationStatus = next
            }
        }
    }

    /// ⇥ and ⇧⇥ step through the forms, wrapping around.
    func cycleForm(by step: Int) -> Bool {
        let current = forms.contains(requestedForm) ? requestedForm : shownForm
        guard !isUnfinished, input == presentedInput, let i = forms.firstIndex(of: current) else { return false }
        select(forms[(i + step + forms.count) % forms.count])
        return true
    }

    func select(_ form: AnswerForm) {
        requestedForm = form
        evaluate()
    }

    /// Esc steps down from a choice to the input to the panel.
    func escape(close: () -> Void) {
        if helpIsOpen { helpIsOpen = false }
        else if highlightedSuggestion != nil || argumentHint != nil {
            dismissSuggestions()
            if exact == nil { evaluate() }
        }
        else if recentSelection != nil { dismissRecentSelection() }
        else if input.isEmpty { close() }
        else { replaceInput(input.startIndex..<input.endIndex, with: "") }
    }

    private func dismissSuggestions() {
        completionChoice = .dismissed
        refreshTargets()
    }

    func rejectPaste(_ message: String) {
        evaluation?.cancel()
        progress?.cancel()
        release()
        evaluationDiagnostic = nil
        statusInput = input
        evaluationStatus = .error(AttributedString(message))
    }

    @discardableResult
    func copyAnswer() -> Bool {
        guard input == presentedInput, !isUnfinished else { return false }
        if let plot {
            let appearance: ColorScheme = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
            let renderer = ImageRenderer(content: MathView.Plot(curves: plot)
                .frame(width: BarController.width)
                .background(Theme.paperSolid)
                .environment(\.colorScheme, appearance))
            renderer.scale = 2
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                  writeCopy(png: png) else { return false }
        } else {
            guard let copyText, writeCopy(copyText) else { return false }
        }
        AccessibilityNotification.Announcement("Copied. " + spokenAnswer).post()
        copyReset?.cancel()
        copied = true
        copyReset = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { copied = false }
        }
        return true
    }

    private func writeCopy(_ text: String = "", png: Data? = nil) -> Bool {
        #if DEBUG
        if let e2eClipboard {
            if let png { e2eClipboard.writeImage(png); return true }
            return e2eClipboard.write(text)
        }
        #endif
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let png { return pasteboard.setData(png, forType: .png) }
        return pasteboard.setString(text, forType: .string)
    }

    var canCopy: Bool { plot == nil && !isUnfinished && input == presentedInput && !answer.isEmpty }

    /// A repeating decimal copies as 0.(476190); the overline mark has no plain-text form.
    var copyText: String? {
        guard canCopy else { return nil }
        if shownForm == .exact, !answer.hasPrefix("\"") { return tree?.exactCopy(exactCopy) ?? answer }
        guard shownForm == .decimal else { return answer }
        return answer.replacing(/¯([0-9]+)/) { "(\($0.1))" }
    }

    /// Divisor count from a prime factorisation: the product of each exponent plus one.
    private static func divisors(_ node: MathNode) -> Int? {
        if case .negate(let magnitude) = node { return divisors(magnitude) }
        let factors: [MathNode]
        if case .multiply(let all) = node { factors = all } else { factors = [node] }
        var count = 1
        for factor in factors {
            let ways: Int
            switch factor {
            case .number("1"), .number("−1"), .number("-1"): continue
            case .number(let p) where !p.hasPrefix("−") && p != "0": ways = 2
            case .power(.number, .number(let exponent)):
                guard let e = Int(exponent), e > 0, e < Int.max else { return nil }
                ways = e + 1
            default: return nil
            }
            let (product, overflow) = count.multipliedReportingOverflow(by: ways)
            guard !overflow else { return nil }
            count = product
        }
        return count
    }
}
