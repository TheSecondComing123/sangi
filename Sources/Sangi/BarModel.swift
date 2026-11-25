import AppKit
import Accessibility
import Observation
import OSLog

struct RecentEntry: Codable, Identifiable {
    let id: UUID
    let input: String
    let text: String
    let approximate: Bool
    let tree: MathNode?

    init(_ input: String, _ answer: Answer) {
        id = UUID()
        self.input = input
        text = answer.text
        approximate = answer.approximate
        tree = answer.tree
    }
}

@MainActor
@Observable
final class BarModel {
    var input = "" {
        didSet {
            guard input != oldValue else { return }
            dismissRecentSelection()
            submitWhenEvaluated = false
        }
    }
    private(set) var answer = ""        // what ⌘C copies, in the form shown
    private(set) var approximate = false
    private(set) var tree: MathNode?    // nil for LaTeX and Code, which are shown as source
    private(set) var shownForm = AnswerForm.exact
    private(set) var forms: [AnswerForm] = []
    private(set) var status: Status?
    private(set) var copied = false

    private var exact: Answer?
    private var presentedInput: String?
    private var requestedForm = AnswerForm.exact
    private let engine = Engine()
    private var evaluation: Task<Void, Never>?
    private var progress: Task<Void, Never>?
    private var copyReset: Task<Void, Never>?
    private var typedForm: AnswerForm?
    private var submitWhenEvaluated = false

    #if DEBUG
    var e2eClipboard: E2E.Clipboard?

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

    init(recentFile: URL? = nil) {
        self.recentFile = recentFile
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
        for expression in ["sqrt(8) + 1/3", "2^200", "factor(360)", "5 km/h to m/s", "isprime(10^9 + 7)"] {
            let answer = await engine.evaluate(expression, form: expression == "2^200" ? .scientific : .exact)
            guard !Task.isCancelled else { return }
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

    func reuse(_ row: RecentEntry) { input = row.input }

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
        if let chosenRecent {
            reuse(chosenRecent)
        } else if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if input == presentedInput, exact != nil { keepAndClear(shownAnswer) }
            else { submitWhenEvaluated = true }
        }
    }

    /// Recent keeps what you saw: 255 to hex keeps 0xFF.
    private var shownAnswer: Answer { Answer(text: answer, approximate: approximate, tree: tree) }

    private func keepAndClear(_ answer: Answer) {
        if keepRecent, recent.first?.input != input {
            var updated = history
            updated.entries.insert(RecentEntry(input, answer), at: 0)
            if updated.entries.count > Self.recentLimit { updated.entries.removeLast() }
            guard saveHistory(updated) else { return }
        }
        input = ""
        evaluate()
    }

    var isFactoring: Bool { requestedForm == .factors || Reading(input).factor }

    /// The forms on offer, with a fixed order per kind and an eligible requested form appended.
    private static func forms(for exact: Answer) -> [AnswerForm] {
        var forms = exact.isInteger ? AnswerForm.integer : AnswerForm.result
        if exact.isInteger {
            if exact.decimalDigitCount >= 16 { forms.append(.scientific) }
            if let typed = exact.typed, typed == .decimal || typed.isCode { forms.append(typed) }
        }
        if exact.tree == nil { forms.removeAll { $0 == .latex || $0 == .code } }
        else if forms.contains(.code), exact.tree?.python == nil { forms.removeAll { $0 == .code } }
        return forms
    }

    /// A plain number to wrap at its digit groups, or code to wrap anywhere; nil for typeset answers.
    var longText: String? {
        if shownForm.isCode { return answer }
        if case .text(let numeral)? = tree, exact?.isInteger == true { return numeral }
        if case .number(let v)? = tree, !v.contains("/"), !v.contains("¯"),
           v.wholeMatch(of: /[−-]?[\d.]+[Ee][+−-]?\d+/) == nil { return MathView.grouped(v) }
        return nil
    }

    /// The one quiet fact on the right of the forms line.
    var note: String? {
        switch shownForm {
        case .code: "in Python"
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

    func warmUp() {
        Task { _ = await engine.evaluate("0") }   // loads libqalculate's definitions before the first keystroke
    }

    /// Re-evaluates on every edit; a newer edit cancels the one still running.
    func evaluate() {
        evaluation?.cancel()
        progress?.cancel()
        let expression = input
        if expression != presentedInput { clear() }
        guard !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            clear()
            requestedForm = .exact
            typedForm = nil
            status = nil
            return
        }

        switch status {
        case .working?, .stopped?: status = nil
        default: break
        }
        let started = ContinuousClock.now
        let progress = Task {
            try? await Task.sleep(until: started + .milliseconds(150), clock: .continuous)
            guard !Task.isCancelled, input == expression else { return }
            status = .working
            try? await Task.sleep(until: started + .seconds(30), clock: .continuous)
            guard !Task.isCancelled, input == expression else { return }
            evaluation?.cancel()
            halt()
        }
        self.progress = progress
        evaluation = Task {
            defer { progress.cancel() }
            guard !Task.isCancelled else { return }
            let exact: Answer
            if let existing = self.exact { exact = existing } else { exact = await engine.evaluate(expression) }
            guard !Task.isCancelled, input == expression else { return }
            if exact.stopped { return halt() }
            var next = exact.message.flatMap { Status.from($0, isError: exact.isError) }
            if next?.isError == true || exact.text.isEmpty {
                submitWhenEvaluated = false
                clear()
                progress.cancel()
                return await say(next)
            }
            if exact.typed != typedForm {
                if let typed = exact.typed { requestedForm = typed }
                else if typedForm == requestedForm { requestedForm = .exact }
                typedForm = exact.typed
            }
            let available = Self.forms(for: exact)
            let selected = available.contains(requestedForm) ? requestedForm : .exact
            if selected != requestedForm, exact.typed == requestedForm, next == nil {
                let message = switch requestedForm {
                case .scientific: "Scientific needs an integer with at least 16 digits"
                case .code: "This answer has no Python form"
                case .latex: "This answer has no LaTeX form"
                default: "\(requestedForm.title) needs a whole number"
                }
                next = .warning(AttributedString(message))
            }

            var shown = exact
            switch selected {
            case .exact: break
            case .latex: shown = Answer(text: exact.tree?.latex ?? exact.text, approximate: exact.approximate)
            case .code: shown = Answer(text: exact.tree?.python ?? exact.text, approximate: exact.approximate)
            case let other:
                var source = expression
                // Keep the value the user saw, including a sample from rand().
                if case .number(let numeral)? = exact.tree {
                    if other == .decimal && exact.approximate { break }
                    if exact.isInteger { source = numeral }
                }
                shown = await engine.evaluate(source, form: other)
                guard !Task.isCancelled, input == expression else { return }
                if shown.stopped { return halt() }
                if let message = shown.message { next = Status.from(message, isError: shown.isError) ?? next }
                if next?.isError == true || shown.text.isEmpty {
                    submitWhenEvaluated = false
                    clear()
                    progress.cancel()
                    return await say(next)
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
            progress.cancel()
            if submitWhenEvaluated {
                submitWhenEvaluated = false
                keepAndClear(shownAnswer)
                if input != expression { return }
            }
            await say(next)
        }
    }

    /// ⌘. stops slow work.
    func stop() -> Bool {
        guard status == .working else { return false }
        evaluation?.cancel()
        progress?.cancel()
        submitWhenEvaluated = false
        clear()
        status = .stopped("Stopped")
        return true
    }

    private func halt() {
        submitWhenEvaluated = false
        clear()
        status = .stopped("Stopped after 30 s")
    }

    private func clear() {
        exact = nil
        presentedInput = nil
        answer = ""
        shownForm = .exact
        forms = []
        approximate = false
        tree = nil
        copied = false
    }

    /// A new message waits a quarter second, so half-typed input doesn't flash; one already showing updates at once.
    private func say(_ next: Status?) async {
        switch status {
        case .error?, .warning?:
            status = next
        default:
            status = nil
            guard next != nil else { return }
            let expression = input
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled, input == expression { status = next }
        }
    }

    /// ⇥ and ⇧⇥ step through the forms, wrapping around.
    func cycleForm(by step: Int) -> Bool {
        let current = forms.contains(requestedForm) ? requestedForm : shownForm
        guard input == presentedInput, let i = forms.firstIndex(of: current) else { return false }
        select(forms[(i + step + forms.count) % forms.count])
        return true
    }

    func select(_ form: AnswerForm) {
        requestedForm = form
        evaluate()
    }

    /// Esc steps down from a choice to the input to the panel.
    func escape(close: () -> Void) {
        if recentSelection != nil { dismissRecentSelection() }
        else if input.isEmpty { close() }
        else { input = "" }
    }

    @discardableResult
    func copyAnswer() -> Bool {
        guard let copyText, writeCopy(copyText) else { return false }
        AccessibilityNotification.Announcement("Copied").post()
        copyReset?.cancel()
        copied = true
        copyReset = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { copied = false }
        }
        return true
    }

    private func writeCopy(_ text: String) -> Bool {
        #if DEBUG
        if let e2eClipboard { return e2eClipboard.write(text) }
        #endif
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    /// A repeating decimal copies as 0.(476190); the overline mark has no plain-text form.
    var copyText: String? {
        guard input == presentedInput, !answer.isEmpty else { return nil }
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
