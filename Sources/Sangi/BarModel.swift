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
    let wordSpans: [Reading.WordSpan]?
    let retained: ResultClipboard.Payload?
    let pastedValues: [BarModel.PastedValue]?
    let usesRepetendGrammar: Bool?

    var needsRepetendReplay: Bool {
        // Earlier Recent entries may have saved implicit multiplication for
        // a spelling that now denotes a repeating decimal.
        guard usesRepetendGrammar != true, retained != nil else { return false }
        let normalized = Reading.normalizedCharacters(input)
        guard Reading.mayContainRepetend(normalized) else { return false }
        return Reading.numbers(normalized, display: true).0.matches(of: Reading.token).contains {
            Reading.repetendParts($0.0) != nil
        }
    }

    @MainActor var spoken: String {
        let value = Answer(text: text, approximate: approximate, tree: tree).spoken
        switch tree {
        case .solutions, .solutionSet, .interval, .plot: return value
        default: return approximate ? value : "equals " + value
        }
    }

    init(_ input: String, _ answer: Answer, id: UUID = UUID(), retained: ResultClipboard.Payload? = nil, pastedValues: [BarModel.PastedValue]? = nil) {
        self.id = id
        self.input = input
        text = answer.text
        approximate = answer.approximate
        tree = answer.tree
        logReading = answer.logReading
        wordSpans = answer.wordSpans.isEmpty ? nil : answer.wordSpans
        self.retained = retained
        self.pastedValues = pastedValues
        usesRepetendGrammar = true
    }
}

@MainActor
@Observable
final class BarModel {
    var input = "" {
        willSet {
            if newValue != input {
                if newValue != readingToggle?.input { readingToggle = nil }
                holdPresentation()
                let quiet = ContinuousClock.now + .milliseconds(45)
                quietUntil = quiet
                burstEnd?.cancel()
                burstEnd = Task {
                    try? await Task.sleep(until: quiet, clock: .continuous)
                    if !Task.isCancelled {
                        quietUntil = nil
                    }
                }
            }
        }
        didSet {
            guard input != oldValue else { return }
            updatePastedValues(from: oldValue)
            if let completedCall, !input.hasPrefix(completedCall.head) { self.completedCall = nil }
            selectionForInput = inputSelection
            dismissRecentSelection()
            completionChoice = .automatic
            submitWhenEvaluated = false
            if pendingForm != nil || (recovery != nil && exact != nil) { requestedForm = shownForm }
            let continuesSuffix = input.utf16.count <= Reading.previewLimit &&
                input.hasPrefix(oldValue) && input.count == oldValue.count + 1
            evaluate(typingAlias: continuesSuffix)
            refreshTargets()
        }
    }
    private var settledWords: (input: String, spans: [Reading.WordSpan])?
    var wordSpans: [Reading.WordSpan] {
        guard settledWords?.input == input, !isComposing, isAppending else { return [] }
        return settledWords?.spans ?? []
    }

    private var settledReading: String?
    var readingContent: String? { presentedInput == input && !isComposing ? settledReading : nil }

    private(set) var answer = ""        // what ⌘C copies, in the form shown
    /// What the bar draws. The previous result is held until the new one lands (at most 150 ms), and Recent stays
    /// after the first key, so the bar resizes once instead of collapsing and regrowing on every keystroke.
    struct Shown {
        var input: String
        var answer: String
        var approximate: Bool
        var tree: MathNode?
        var form: AnswerForm
        var forms: [AnswerForm]
        var moreForms: [AnswerForm]
        var deferredForms: [AnswerForm]
        var long: String?
        var summary: String?
        var note: String?
        var slotCondition: String?
        var baseTitle: String?
        var machineWord: MachineWord?
        var plotNote: String?
        var status: Status?
        var fixes: [InputDiagnostic.Fix]
        var reading: Bool
        var footer: Footer
        var showsResult: Bool
        var recoveryAction: String?
        var hasCopy: Bool
        var stale: Bool
        var spokenConditions: String?
        var precisionSpeech: String?
        var modulus: String?
        var variables: [SessionScope.Definition]
        var rewriteRequested: Bool
        var checkedIntegral: Bool

        struct FormSegment {
            let form: AnswerForm
            let label: String
            let selected: Bool
            let index: Int
            let count: Int
        }

        var durationUnit: ElapsedDuration.Unit?

        var formSegments: [FormSegment] {
            forms.enumerated().map { index, choice in
                FormSegment(form: choice, label: title(for: choice),
                            selected: choice == form, index: index + 1, count: forms.count)
            }
        }

        func title(for form: AnswerForm) -> String {
            if form == .base { return baseTitle ?? form.title }
            if form == .binaryWidth { return machineWord?.title ?? form.title }
            if form == .durationUnit { return durationUnit?.rawValue ?? form.title }
            return form.title
        }

        var plot: [PlotSeries]? {
            if case .plot(let curves) = tree { return curves }
            return nil
        }
    }
    private(set) var held: Shown?
    private var holdDeadline: ContinuousClock.Instant?
    private var quietUntil: ContinuousClock.Instant?
    private var cardHeight: CGFloat?
    var reservedCardHeight: CGFloat? { held != nil || quietUntil != nil ? cardHeight : nil }
    private(set) var progressCardHeight: CGFloat?
    @ObservationIgnored private var burstEnd: Task<Void, Never>?
    @ObservationIgnored var measureCardHeight: (() -> CGFloat?)?
    private var pendingStatus: Status?
    var shown: Shown {
        if let held { return held }
        let summary = answerTooLarge
        let message = status ?? pendingStatus
        let fixes = message == nil ? [] : layoutDiagnostic?.fixes ?? []
        let modulus = exact?.message == "Composite modulus" && !fixes.isEmpty ? InputDiagnostic.modulus(in: input).map {
            input[$0.operand].trimmingCharacters(in: .whitespaces)
        } : nil
        let footer = footer
        let missingTargetShowsBase = pendingConversionSource != nil
        let showForms = !missingTargetShowsBase
        return Shown(input: presentedInput ?? input, answer: summary ?? answer, approximate: approximate,
                     tree: summary == nil ? tree : nil,
                     form: shownForm, forms: showForms ? forms : [], moreForms: showForms ? moreForms : [],
                     deferredForms: resolution?.presentationOffers.deferred ?? [], long: nil,
                     summary: summary, note: slot, slotCondition: slotCondition, baseTitle: exact?.baseTitle,
                     machineWord: exact?.machineWord, plotNote: plotNote,
                     status: message, fixes: fixes, reading: !fixes.isEmpty && layoutDiagnostic?.isReading == true,
                     footer: footer, showsResult: message != nil || plot != nil || exact?.draftTarget == true || missingTargetShowsBase || !isUnfinished,
                     recoveryAction: recoveryAction, hasCopy: plot != nil || canCopyResult, stale: answerStale,
                     spokenConditions: spokenSlotCondition, precisionSpeech: answerQualifications,
                     modulus: modulus, variables: variables,
                     rewriteRequested: exact?.authoredForm?.isRewrite == true && exact?.isPolynomial == false,
                     checkedIntegral: exact?.native?.exactErf == true || exact?.native?.estimatedError != nil,
                     durationUnit: exact?.value?.temporal?.durationUnit)
    }

    enum Footer {
        case none, matrix, recent
        case hint(ArgumentHint)
        case suggestions(rows: [Suggestion], selected: String?, source: String?, answer: Answer?, acceptsTab: Bool)

        var showsSuggestions: Bool {
            if case .suggestions = self { return true }
            return false
        }
    }

    private var footer: Footer {
        if input.utf16.count <= Reading.previewLimit, Reading.openMatrix(input) { return .matrix }
        if let argumentHint { return .hint(argumentHint) }
        let rows = suggestions
        if !rows.isEmpty {
            let source: String? = if case .target(let left, _)? = targetQuery { left } else { exampleExpression }
            return .suggestions(rows: rows, selected: highlighted(in: rows)?.id, source: source,
                                answer: exampleAnswer, acceptsTab: tabSuggestion(in: rows) != nil)
        }
        return input.isEmpty ? .recent : .none
    }

    private(set) var approximate = false
    private(set) var tree: MathNode?    // nil for LaTeX and Code, which are shown as source
    private(set) var shownForm = AnswerForm.exact
    private var resolution: Resolution?
    var forms: [AnswerForm] { resolution?.presentationOffers.row ?? [] }
    var moreForms: [AnswerForm] { resolution?.presentationOffers.named ?? [] }
    var formsAccessible: Bool { !helpIsOpen && (held == nil || presentedInput == input) }
    func isDeferredForm(_ form: AnswerForm) -> Bool { resolution?.presentationOffers.deferred.contains(form) == true }
    var moreTitle: String { moreForms.contains(shownForm) ? title(for: shownForm) : "More" }
    var selectedFormIndex: Int? {
        forms.firstIndex(of: shownForm) ?? (moreForms.contains(shownForm) ? forms.count : nil)
    }
    var status: Status? { statusInput == input ? evaluationStatus : nil }
    var diagnostic: InputDiagnostic? { status == nil ? nil : layoutDiagnostic }
    var layoutDiagnostic: InputDiagnostic? {
        guard statusInput == input else { return nil }
        switch status ?? pendingStatus {
        case .error?, .warning?, .info?: return evaluationDiagnostic
        default: return nil
        }
    }
    var logReading: String? { exact?.logReading }
    private(set) var copied = false

    private var exact: Answer?
    private var lastGood: (answer: Answer, form: AnswerForm)?
    private var scope = SessionScope()
    private var pendingDefinitions: [SessionScope.Definition]?
    private var presentedInput: String?
    struct PastedValue: Codable, Sendable {
        var range: NSRange
        let payload: ResultClipboard.Payload
        let fallback: String
        var showsDecodedInteger: Bool? = nil
    }
    private var pastedValues: [PastedValue] = []
    private var pasteInput = ""
    private struct PasteState {
        let input: String
        let values: [PastedValue]
    }
    private struct PasteEdit {
        let before: PasteState
        let after: PasteState
    }
    private var presetPasteState: PasteState?
    private var pasteUndo: [PasteEdit] = []
    private var pasteRedo: [PasteEdit] = []
    private var undoDirection: Bool?
    private var editorEdit: (range: NSRange, backspace: Bool)?
    private var requestedForm = AnswerForm.exact
    #if DEBUG
    private var launchForm: FormID?
    #endif
    private let engine: Engine
    private let defaults: UserDefaults?
    let barPositions: BarPositionStore
    var barWidth = BarController.width
    var barVisibleHeight: CGFloat?
    var barPositionMode: BarPositionMode {
        didSet { defaults?.set(barPositionMode.rawValue, forKey: "barPositionMode") }
    }
    @ObservationIgnored var resetBarPosition: (() -> Void)?

    var math: MathOptions {
        didSet {
            guard math != oldValue else { return }
            math.save(to: defaults)
            readingToggle = nil
            helpLibraryExamples = [:]
            if isSearchingHelp, helpPreviewID != nil { scheduleHelpExample() }
            let recovering = recoveryAction != nil
            let refresh = targetQuery != nil
            invalidateTargets()
            var previous = oldValue
            previous.decimalPlaces = math.decimalPlaces
            if previous != math {
                if recovering {
                    presentedInput = nil
                } else {
                    clear()
                    lastGood = nil
                    if evaluationStatus?.isWorking != true { evaluationStatus = nil }
                }
                examples = []
                libraryExamples = [:]
                helpExamples = [:]
            } else if recovering || (shownForm != .decimal && requestedForm != .decimal && !refresh) { return }
            if !recovering { evaluate() }
            if refresh { refreshTargets() }
        }
    }

    var exactCopy: ExactCopy {
        didSet { defaults?.set(exactCopy.rawValue, forKey: "exactCopy") }
    }
    var codeLanguage: CodeLanguage {
        didSet {
            guard codeLanguage != oldValue else { return }
            defaults?.set(codeLanguage.rawValue, forKey: "codeLanguage")
            invalidateTargets()
            if recoveryAction == nil, let exact, !exact.isQuantity, !exact.isSolve,
               !exact.isInteger || exact.typed == .code || targetQuery != nil { evaluate() }
            refreshTargets()
        }
    }
    var textSize: BarTextSize {
        didSet { defaults?.set(textSize.rawValue, forKey: "textSize") }
    }
    private(set) var helpPage: HelpPage? {
        didSet {
            if helpPage != nil { formAnnouncement.cancel() }
        }
    }
    var helpIsOpen: Bool {
        get { helpPage != nil }
        set { setHelpPage(newValue ? .basics : nil) }
    }
    var isSearchingHelp: Bool { helpPage == .library }
    var helpQuery = "" {
        didSet {
            guard helpQuery != oldValue, isSearchingHelp else { return }
            recordHelpEdit?(oldValue)
            if !isComposing { updateHelpResults() }
        }
    }
    var helpQuerySelection: TextSelection?
    private(set) var helpRows: [HelpLibrary.Entry] = []
    private var helpIndex = 0
    private var helpOrigin: BarFocus?
    var selectedHelpEntry: HelpLibrary.Entry? { isSearchingHelp && helpRows.indices.contains(helpIndex) ? helpRows[helpIndex] : nil }
    private(set) var helpLibraryExamples: [String: Answer] = [:]
    @ObservationIgnored var prepareHelpField: ((Bool) -> Void)?
    @ObservationIgnored var syncHelpField: (() -> Void)?
    @ObservationIgnored var clearHelpField: (() -> Void)?
    @ObservationIgnored var recordHelpEdit: ((String) -> Void)?
    @ObservationIgnored private let helpAnnouncement = FormAnnouncement()
    @ObservationIgnored private var helpPreview: Task<Void, Never>?
    @ObservationIgnored private var helpPreviewID: String?

    func cycleHelp() {
        switch helpPage {
        case nil: setHelpPage(.basics)
        case .basics: setHelpPage(.library)
        case .library: setHelpPage(nil)
        }
    }

    private func setHelpPage(_ page: HelpPage?) {
        guard helpPage != page else { return }
        if helpPage == nil { helpOrigin = keyboardFocus }
        let switchingField = page == .library || isSearchingHelp
        if switchingField { prepareHelpField?(page == .library) }
        if page == .library {
            helpQuery = ""
            helpQuerySelection = nil
            keyboardFocus = .input
        }
        helpPage = page
        if switchingField { syncHelpField?() }
        if page == .library { updateHelpResults() }
        else {
            helpAnnouncement.cancel()
            cancelHelpPreview()
            if page == nil {
                keyboardFocus = helpOrigin ?? .input
                helpOrigin = nil
            }
        }
    }

    private func updateHelpResults() {
        helpRows = HelpLibrary.search(helpQuery)
        helpIndex = 0
        if !helpQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { scheduleHelpExample() }
        else { cancelHelpPreview() }
        helpAnnouncement.schedule { [weak self] in
            guard let self, isSearchingHelp, !isComposing, isBarVisible?() == true else { return }
            AccessibilityNotification.Announcement("Library, \(helpRows.count) results").post()
        }
    }

    func moveHelpSelection(by direction: Int, wrapping: Bool = false) {
        guard !helpRows.isEmpty else { return }
        let next = helpIndex + direction
        let index = wrapping ? (next + helpRows.count) % helpRows.count : min(max(0, next), helpRows.count - 1)
        guard index != helpIndex else { return }
        helpIndex = index
        scheduleHelpExample()
        let row = helpRows[index]
        AccessibilityNotification.Announcement("\(row.template), \(index + 1) of \(helpRows.count)").post()
    }

    private func cancelHelpPreview() {
        helpPreview?.cancel()
        helpPreview = nil
        helpPreviewID = nil
    }

    private func scheduleHelpExample() {
        cancelHelpPreview()
        guard let row = selectedHelpEntry, helpLibraryExamples[row.id] == nil else { return }
        helpPreviewID = row.id
        let options = math
        let expression = HelpView.spelling(row.example, caretIsXOR: options.caretIsXOR)
        let resolver = Resolver(engine: engine)
        helpPreview = Task { [weak self] in
            // Only the selected row asks for a preview. The unfiltered landing page uses literals.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let result = await resolver.evaluate(EvaluationInput(expression, math: options), preview: true)
            guard let self, !Task.isCancelled, options == math, let view = result.view, result.status.successful else { return }
            helpLibraryExamples[row.id] = Answer(text: view.text, approximate: view.displayFidelity != .exact, tree: view.tree,
                                                  note: result.slot, conditions: view.visibleConditions)
        }
    }
    var keyboardFocus = BarFocus.input
    private(set) var menuInitiator: BarFocus?
    @ObservationIgnored var openMoreForms: (() -> Void)?
    @ObservationIgnored var openReadings: (() -> Void)?

    var nativeKeyboardNavigation: Bool {
        #if DEBUG
        if E2E.enabled { return false }
        #endif
        return NSApp?.isFullKeyboardAccessEnabled == true
    }

    var focusedSurface: BarFocus {
        if menuInitiator != nil { return .menu }
        if helpIsOpen { return .help }
        return keyboardFocus
    }

    func nextKeyboardFocus(from focus: BarFocus, by direction: Int) -> BarFocus {
        var loop: [BarFocus] = [.input]
        if held == nil, (diagnostic?.fixes.count ?? 0) > 1 { loop.append(.readings) }
        if held == nil, pendingConversionSource == nil, !forms.isEmpty || !moreForms.isEmpty { loop.append(.forms) }
        if held == nil, !suggestions.isEmpty { loop.append(.suggestions) }
        if held == nil, canCopyResult { loop.append(.copy) }
        let index = loop.firstIndex(of: focus) ?? 0
        return loop[(index + direction + loop.count) % loop.count]
    }

    func dismissMoreForms() {
        if let menuInitiator { keyboardFocus = menuInitiator }
        menuInitiator = nil
    }

    /// The readings pull-down: every fix of the status row, the first one marked ⌘↩.
    func beginReadings() -> [InputDiagnostic.Fix] {
        guard held == nil, !helpIsOpen, menuInitiator == nil, let fixes = diagnostic?.fixes, fixes.count > 1 else { return [] }
        menuInitiator = keyboardFocus
        return fixes
    }

    /// Cancelling gives focus back to the button; a chosen reading rewrites the input, so typing goes on there.
    func endReadings(choosing index: Int?) {
        dismissMoreForms()
        guard let index else { return }
        applyFix(index)
        keyboardFocus = .input
    }

    func beginMoreForms() -> [AnswerForm] {
        guard held == nil, !helpIsOpen, menuInitiator == nil, pendingConversionSource == nil, !moreForms.isEmpty else { return [] }
        menuInitiator = keyboardFocus
        return moreForms
    }
    private(set) var helpExamples: [String: Answer] = [:]

    func loadHelpExamples() async {
        guard helpExamples.isEmpty else { return }
        let options = math
        var examples: [String: Answer] = [:]
        for source in HelpView.actions {
            let typed = HelpView.spelling(source, caretIsXOR: options.caretIsXOR)
            let answer = await engine.evaluate(typed, math: options, preview: true)
            guard !Task.isCancelled, !answer.isBusy else { return }
            if let form = answer.typed, form != .exact {
                examples[source] = await engine.evaluate(typed, form: form, math: options, preview: true)
            } else {
                examples[source] = answer
            }
            guard !Task.isCancelled, examples[source]?.isBusy != true else { return }
        }
        let resolver = Resolver(engine: engine)
        for example in HelpView.forms {
            let typed = HelpView.spelling(example.source, caretIsXOR: options.caretIsXOR)
            let resolution = await resolver.evaluate(EvaluationInput(typed, math: options), preview: true)
            guard !Task.isCancelled, resolution.status.request != .busy else { return }
            if let view = resolution.view, example.matches(resolution) {
                examples[example.source] = Answer(text: view.text, approximate: view.displayFidelity != .exact, tree: view.tree)
            }
        }
        if options == math { helpExamples = examples }
    }

    func useHelpExample(_ source: String) {
        helpIsOpen = false
        keyboardFocus = .input
        _ = replaceInput(input.startIndex..<input.endIndex, with: HelpView.spelling(source, caretIsXOR: math.caretIsXOR))
    }

    var spokenAnswer: String {
        if let summary = answerTooLarge { return summary }
        var spoken = shownAnswer
        if shownForm.isCode || shownForm == .latex && exact?.isSolve == true {
            spoken.tree = exact?.tree ?? lastGood?.answer.tree
        }
        return [spoken.spoken, spokenSlotCondition, answerQualifications].compactMap { $0 }.joined(separator: ", ")
    }

    @ObservationIgnored private let formAnnouncement = FormAnnouncement()
    @ObservationIgnored var isBarVisible: (() -> Bool)?
    @ObservationIgnored private var lastSpokenForm: String?
    #if DEBUG
    private(set) var lastFormAnnouncement: String?
    private(set) var formAnnouncementCount = 0
    #endif

    func cancelFormAnnouncement() {
        formAnnouncement.cancel()
    }

    private func announceSettledForm(_ form: AnswerForm) {
        guard !helpIsOpen, !isComposing, isBarVisible?() == true else { return }
        formAnnouncement.schedule { [weak self] in
            guard let self, !isComposing, isBarVisible?() == true else { return }
            let message = "\(title(for: form)): \(spokenAnswer)"
            guard message != lastSpokenForm else { return }
            lastSpokenForm = message
            #if DEBUG
            if E2E.enabled {
                lastFormAnnouncement = message
                formAnnouncementCount += 1
                return
            }
            #endif
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private var shownLanguage: CodeLanguage?
    private var evaluation: Task<Void, Never>?
    private var progress: Task<Void, Never>?
    private var copyReset: Task<Void, Never>?
    private struct WorkKey: Equatable {
        let input: String
        let form: AnswerForm
        var math: MathOptions
        let bindings: [String: ObjectIdentifier]

        init(input: String, form: AnswerForm, math: MathOptions, bindings: [String: EngineValue]) {
            self.input = input
            self.form = form
            self.math = math
            if form != .decimal { self.math.decimalPlaces = 0 }
            self.bindings = bindings.mapValues(ObjectIdentifier.init)
        }
    }
    private struct Recovery {
        let key: WorkKey
        let checkpoint: EngineValue?
    }

    @ObservationIgnored private var revision: UInt64 = 0
    private var recovery: Recovery?
    private(set) var pendingForm: AnswerForm?
    #if DEBUG
    var heldFormWork: (form: AnswerForm, hold: FlintHold)?
    #endif
    private var submitWhenEvaluated = false
    private var evaluationStatus: Status?
    private var evaluationDiagnostic: InputDiagnostic?
    private var statusInput: String?
    @ObservationIgnored var editField: ((NSRange?, String, (NSRange) -> Bool) -> Bool)?
    @ObservationIgnored var keepCaretVisible: (() -> Void)?
    @ObservationIgnored var hideCaret: ((Bool) -> Void)?
    @ObservationIgnored var fieldMatchesInput: (() -> Bool)?
    private var selectionForInput: TextSelection?
    var isComposing = false {
        didSet {
            guard isComposing != oldValue else { return }
            if isComposing { cancelFormAnnouncement() }
            if isSearchingHelp {
                if isComposing { cancelHelpPreview() } else { updateHelpResults() }
            } else { refreshTargets() }
        }
    }
    var variables: [SessionScope.Definition] { scope.definitions }
    var inputSelection: TextSelection? {
        didSet {
            // AppKit can deliver the caret for the new text before the text binding catches up.
            guard fieldMatchesInput?() != false, inputSelection != selectionForInput else { return }
            let previousRange = selection
            selectionForInput = inputSelection
            // Affinity and an implicit end caret can change without moving the insertion point.
            guard selection != previousRange else { return }
            if completionChoice != .dismissed { completionChoice = .automatic }
            refreshTargets()
        }
    }

    private enum CompletionChoice: Equatable {
        case automatic, selected(String), dismissed
    }
    private var completionChoice: CompletionChoice = .automatic
    @ObservationIgnored private var lastSuggestionAnnouncementKey: String?
    private var targetRequest: Task<Void, Never>?
    private var requestedTargetQuery: Completion?
    private var requestedTargetInput: String?
    private struct TargetPreview {
        let source: String
        let query: Completion
        let value: EngineValue?
        let values: [String: Answer]
        let rows: [Suggestion]
    }
    private var targetPreview: TargetPreview?
    private var draftTarget: (input: String, source: String)?
    private var libraryExamples: [String: Answer] = [:]
    private var completedCall: (entry: LibraryEntry, head: String)?

    #if DEBUG
    var e2eClipboard: E2E.Clipboard?
    var e2eTargetPreviewDelay: Duration = .zero
    var beforeTargetPreviewPublishes: ((Completion) async -> Void)?
    var targetPreviewTask: Task<Void, Never>? { targetRequest }

    func waitForTargetPreview() async { await targetRequest?.value }
    func waitForProgress() async { await progress?.value }
    private(set) var e2eSuggestionAnnouncement: String?

    func resetScope() {
        scope = SessionScope()
        clear()
        lastGood = nil
        evaluate()
    }

    #endif

    func waitForEvaluation() async {
        while true {
            let generation = revision
            await evaluation?.value
            if revision == generation { return }
        }
    }

    static let recentLimit = 500
    private static let log = Logger(subsystem: "Sangi", category: "Recent")
    static let supportDirectory = URL.applicationSupportDirectory.appending(path: "Sangi", directoryHint: .isDirectory)
    private let recentFile: URL?
    private var recentReadFailed = false
    private(set) var recentWarning: String?
    private var history = History()
    private var examples: [RecentEntry] = []
    private(set) var recentSelection: Int?

    private struct History: Codable {
        var keepRecent = true
        var entries: [RecentEntry] = []
    }

    init(recentFile: URL? = nil, defaults: UserDefaults? = nil, engine: Engine = Engine()) {
        self.engine = engine
        self.recentFile = recentFile
        self.defaults = defaults
        barPositions = BarPositionStore(defaults: defaults)
        barPositionMode = defaults?.string(forKey: "barPositionMode").flatMap(BarPositionMode.init(rawValue:)) ?? .remember
        math = MathOptions(defaults: defaults)
        exactCopy = defaults?.string(forKey: "exactCopy").flatMap(ExactCopy.init(rawValue:)) ?? .plain
        codeLanguage = defaults?.string(forKey: "codeLanguage").flatMap(CodeLanguage.init(rawValue:)) ?? .python
        textSize = defaults.flatMap { BarTextSize(rawValue: $0.integer(forKey: "textSize")) } ?? .standard
        guard let recentFile else { return }
        do {
            history = try JSONDecoder().decode(History.self, from: Data(contentsOf: recentFile))
            history.entries = Array(history.entries.prefix(Self.recentLimit))
        } catch CocoaError.fileReadNoSuchFile {
            let backup = recentFile.appendingPathExtension("unreadable")
            if FileManager.default.fileExists(atPath: backup.path) {
                history.keepRecent = Self.recoveredKeepRecent(from: backup)
            }
        } catch {
            Self.log.error("Could not read Recent: \(error.localizedDescription, privacy: .public)")
            // Keep an opt-out from readable metadata, and use a safe default when the file is corrupt.
            history.keepRecent = Self.recoveredKeepRecent(from: recentFile)
            recentReadFailed = true
            let backup = recentFile.appendingPathExtension("unreadable")
            do {
                try FileManager.default.moveItem(at: recentFile, to: backup)
                recentReadFailed = false
                recentWarning = "Couldn’t read Recent. A copy was saved."
            } catch {
                recentWarning = "Couldn’t read Recent."
            }
        }
    }

    private static func recoveredKeepRecent(from file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return object["keepRecent"] as? Bool ?? false
    }

    var recent: [RecentEntry] { history.entries }
    var recentRows: [RecentEntry] { recent.isEmpty ? examples : recent }
    var chosenRecent: RecentEntry? {
        let rows = recentRows
        guard let recentSelection, rows.indices.contains(recentSelection) else { return nil }
        return rows[recentSelection]
    }

    private var selection: Range<String.Index> {
        if case .selection(let range)? = selectionForInput?.indices, range.upperBound <= input.endIndex {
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

    /// After a reading's fix, the input it produced and the reading that switches back.
    @ObservationIgnored private var readingToggle: (input: String, back: InputDiagnostic)?

    @discardableResult
    func applyFix(_ index: Int = 0) -> Bool {
        if recoveryAction != nil {
            evaluate(continuing: true)
            return true
        }
        guard let diagnostic, diagnostic.fixes.indices.contains(index) else { return false }
        let fix = diagnostic.fixes[index]
        guard let range = Range(fix.range, in: input) else { return false }
        let original = String(input[range])
        var rewritten = input
        rewritten.replaceSubrange(range, with: fix.replacement)
        guard replaceInput(range, with: fix.replacement) else { return false }
        if diagnostic.isReading {
            let back = NSRange(location: fix.range.location, length: fix.replacement.utf16.count)
            // "Use 1/(2x)" says the grouping; the typed "1/2x" wouldn't.
            let example = diagnostic.message.flatMap { $0.hasPrefix("Read as ") ? String($0.dropFirst(8)) : nil } ?? original
            readingToggle = (rewritten, InputDiagnostic(
                fixes: [.init(label: fix.label, example: example, spokenExample: example, range: back, replacement: original)],
                message: "Read as \(fix.example)", isReading: true))
        }
        return true
    }

    private var workKey: WorkKey {
        WorkKey(input: input, form: requestedForm, math: math, bindings: scope.bindings)
    }

    var canKeepGoing: Bool {
        guard let recovery, recovery.checkpoint != nil else { return false }
        return recovery.key == workKey
    }

    var recoveryAction: String? {
        guard recovery != nil, case .stopped? = status else { return nil }
        return canKeepGoing ? "Keep going" : "Retry"
    }

    var statusAction: String? {
        if status?.isWorking == true { return "Stop ⌘." }
        return recoveryAction ?? diagnostic?.fix?.label
    }

    var statusActionAccessibilityName: String? {
        if let fix = diagnostic?.fix { return fix.accessibilityName }
        return status?.isWorking == true ? Self.stopAccessibilityName : recoveryAction
    }

    static let stopAccessibilityName = "Stop calculation"

    private(set) var partialDigits: String?

    var argumentHint: ArgumentHint? {
        guard input.utf16.count <= Reading.previewLimit, completionChoice != .dismissed else { return nil }
        return Completion.hint(in: input[..<selection.lowerBound], preferred: completedCall)
    }

    private var completion: Completion? {
        guard input.utf16.count <= Reading.previewLimit, completionChoice != .dismissed, !isComposing,
              selection.lowerBound == input.endIndex, argumentHint == nil else { return nil }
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
            let names = Set(scope.definitions.map(\.name))
            if names.contains(prefix) || prefix == "ans" && scope.ans != nil { return [] }
            // Engine.bind reads rr as r·r once r is defined.
            if prefix.count > 1, prefix.allSatisfy({ names.contains(String($0)) }) { return [] }
            return Completion.word(prefix).words(in: input, recent: recent, variables: variables)
        case .unit(let prefix)?: return Completion.unit(prefix).unitMatches.prefix(5).map { .unit($0, nil) }
        case let query?:
            guard case .target(let source, let prefix) = query, let targetPreview,
                  source == targetPreview.source, targetPreview.value === resolution?.value else { return [] }
            if query == targetPreview.query { return targetPreview.rows }
            if query.canonicalTarget { return [] }
            let matches = targetPreview.rows.filter { $0.matchesTarget(prefix) }
            return matches.contains { $0.insertion == prefix } ? [] : matches
        case nil: return []
        }
    }

    var highlightedSuggestion: Suggestion? {
        highlighted(in: suggestions)
    }

    private func highlighted(in rows: [Suggestion]) -> Suggestion? { selected(in: rows) ?? rows.first }

    private func selected(in rows: [Suggestion]) -> Suggestion? {
        guard case .selected(let id) = completionChoice else { return nil }
        return rows.first { $0.id == id }
    }

    var isUnfinished: Bool {
        guard input.utf16.count <= Reading.previewLimit else { return false }
        if statusInput == input {
            switch evaluationStatus {
            case .error?, .warning?: return false
            default: break
            }
        }
        if let (start, end) = Reading.percentChange(in: input), start.isEmpty || end.isEmpty { return true }
        guard argumentHint == nil else { return false }
        if pendingConversionSource != nil || presentedInput == input && exact?.draftTarget == true || Reading.isIncompleteNumber(input) || Reading.openMatrix(input)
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
        let row = isSearchingHelp ? nil : highlightedSuggestion
        let key = row?.announcementKey
        guard key != lastSuggestionAnnouncementKey else { return }
        lastSuggestionAnnouncementKey = key
        guard let row else { return }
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
        default: return highlightedSuggestion?.preview
        }
    }

    private func refreshTargets() {
        let query = targetQuery
        // The edit and selection bindings can briefly disagree. Only discard previews if the
        // text has actually left this source, and expose them only through the current query.
        if let targetPreview {
            switch query ?? Completion.atEnd(of: input) {
            case .target(let source, _)? where source == targetPreview.source: break
            default: self.targetPreview = nil
            }
        }
        guard query != requestedTargetQuery || input != requestedTargetInput else { return }
        requestedTargetQuery = query
        requestedTargetInput = input
        targetRequest?.cancel()
        guard let query, case .target(let source, _) = query, !query.canonicalTarget else { return }
        let options = math
        let language = codeLanguage
        let typed = input
        let settled = evaluation
        targetRequest = Task {
            // Coalesce rapid edits before a preview enters the Calculator lane.
            try? await Task.sleep(for: .milliseconds(20))
            await settled?.value
            guard !Task.isCancelled, input == typed, targetQuery == query, math == options,
                  presentedInput == source, let retained = resolution, !retained.hasWrittenSuffix,
                  recoveryAction == nil, status?.kind != "stopped" else { return }
            let cached = targetPreview.flatMap { $0.value === retained.value ? $0.values : nil } ?? [:]
            let result = await query.targets(of: retained, using: engine, cached: cached)
            #if DEBUG
            await beforeTargetPreviewPublishes?(query)
            if e2eTargetPreviewDelay > .zero { try? await Task.sleep(for: e2eTargetPreviewDelay) }
            #endif
            if !Task.isCancelled, input == typed, targetQuery == query, math == options, codeLanguage == language {
                targetPreview = TargetPreview(source: source, query: query, value: retained.value, values: result.values, rows: result.rows)
            }
        }
    }

    private func invalidateTargets() {
        targetRequest?.cancel()
        targetPreview = nil
        requestedTargetQuery = nil
        requestedTargetInput = nil
    }

    func loadExample(_ expression: String) async {
        guard libraryExamples[expression] == nil else { return }
        let options = math
        let form = LibraryEntry.entries.first { $0.example == expression }?.previewForm ?? .exact
        let answer = await engine.evaluate(expression, form: form, math: options, preview: true)
        if !Task.isCancelled, !answer.stopped, !answer.isBusy, options == math { libraryExamples[expression] = answer }
    }

    func moveSuggestion(by step: Int) -> Bool {
        let rows = suggestions
        guard !rows.isEmpty else { return false }
        let id = highlighted(in: rows)?.id
        let index = rows.firstIndex { $0.id == id } ?? 0
        completionChoice = .selected(rows[min(max(index + step, 0), rows.count - 1)].id)
        announceSuggestion()
        return true
    }

    func acceptTabSuggestion() -> Bool {
        guard let suggestion = tabSuggestion(in: suggestions) else { return false }
        return acceptSuggestion(suggestion)
    }

    private func tabSuggestion(in rows: [Suggestion]) -> Suggestion? {
        if let explicit = selected(in: rows) { return explicit }
        if case .target(_, let prefix)? = completion, let first = rows.first, case .form = first,
           rows.count == 1 || !first.ghost(after: prefix).isEmpty { return first }
        guard rows.count == 1, let only = rows.first, let completion, isUnfinished,
              !only.ghost(after: completion.prefix).isEmpty else { return nil }
        return only
    }

    private func suggestionEdit(_ row: Suggestion) -> String? {
        guard let completion else { return nil }
        let updated = row.edit(input, prefix: completion.prefix)
        return updated == input ? nil : updated
    }

    @discardableResult
    func acceptSuggestion(_ suggestion: Suggestion? = nil) -> Bool {
        // A finished line such as `3 + 4 ` keeps ⇥ for forms until a row is picked with ↑↓.
        let rows = suggestions
        guard suggestion != nil || isUnfinished || selected(in: rows) != nil else { return false }
        let row = if let suggestion { rows.first { $0.id == suggestion.id } } else { highlighted(in: rows) }
        guard let row, let completion, suggestionEdit(row) != nil else { return false }
        if case .recent = row {
            guard replaceInput(input.startIndex..<input.endIndex, with: row.insertion) else { return false }
            dismissSuggestions()
            return true
        }
        let start = input.index(input.endIndex, offsetBy: -completion.prefix.count)
        return replaceInput(start..<input.endIndex, with: row.replacement) {
            if case .library(let entry) = row, entry.name == "inv" {
                completedCall = (entry, String(input[..<start]) + row.replacement)
            }
            return true
        }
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
        for expression in ["sqrt(8) + 1/3", long, "factor(360)", "5 km/h to m/s", "isprime(10" + power + "9 + 7)",
                           "0.375 as a fraction"] {
            let answer = await engine.evaluate(expression, form: expression == long ? .scientific : .exact, math: options, preview: true)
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

    func reuse(_ row: RecentEntry) {
        replaceInput(input.startIndex..<input.endIndex, with: row.input) {
            let restored = (row.needsRepetendReplay ? nil : row.retained).map {
                PastedValue(range: NSRange(location: 0, length: row.input.utf16.count), payload: $0, fallback: row.input)
            }
            presetPasteState = PasteState(input: input, values: pastedValues)
            pasteInput = row.input
            pastedValues = row.pastedValues ?? restored.map { [$0] } ?? []
            return true
        }
    }

    func prepareResultPaste(_ clipboard: ResultClipboard, replacing selection: NSRange? = nil) -> String? {
        let selected = selection ?? NSRange(location: 0, length: input.utf16.count)
        guard let range = Range(selected, in: input) else { return nil }
        guard let payload = clipboard.payload else {
            if selected.length == input.utf16.count, !pastedValues.isEmpty {
                if clipboard.text == input {
                    pastedValues = []
                    clear()
                    evaluate()
                } else {
                    presetPasteState = PasteState(input: input, values: pastedValues)
                    pastedValues = []
                    pasteInput = clipboard.text
                }
            }
            return nil
        }
        let entireLine = selected.length == input.utf16.count
        let source = payload.interpretation.expression
        let replacement = entireLine ? source : "(" + source + ")"
        var edited = input
        edited.replaceSubrange(range, with: replacement)
        presetPasteState = PasteState(input: input, values: pastedValues)
        pastedValues = Self.shiftedPastes(pastedValues, across: selected, replacementLength: replacement.utf16.count)
        pastedValues.append(PastedValue(range: NSRange(location: selected.location, length: replacement.utf16.count),
                                       payload: payload, fallback: clipboard.text,
                                       showsDecodedInteger: entireLine && payload.form == .binaryWidth ? true : nil))
        pasteInput = edited
        if entireLine { discardPreviousAnswer() }
        if edited == input {
            presetPasteState = nil
            clear()
            evaluate()
        }
        return replacement
    }

    func preparePublicConditionPaste(_ text: String, replacing selection: NSRange) -> (text: String, caret: Int)? {
        guard selection.length < input.utf16.count,
              let annotation = Reading.conditionAnnotation(in: text) else { return nil }
        let existing = Reading.conditionAnnotation(in: input)
        let body = existing?.expression ?? input
        guard input.hasPrefix(body), let range = Range(selection, in: body) else { return nil }
        let replacement = "(" + annotation.expression + ")"
        var edited = body
        edited.replaceSubrange(range, with: replacement)
        let conditions = (existing?.conditions ?? []) + annotation.conditions
        guard conditions.count <= 32 else { return nil }
        edited += AnswerForm.conditionSuffix(conditions, form: .exact)
        presetPasteState = PasteState(input: input, values: pastedValues)
        pastedValues = Self.shiftedPastes(pastedValues, across: selection, replacementLength: replacement.utf16.count)
        pasteInput = edited
        return (edited, selection.location + replacement.utf16.count)
    }

    func withEditorEdit(_ range: NSRange?, backspace: Bool = false, _ action: () -> Void) {
        let previous = editorEdit
        editorEdit = range.map { ($0, backspace) }
        defer { editorEdit = previous }
        action()
    }

    func withPasteUndo(redo: Bool, _ action: () -> Void) {
        undoDirection = redo
        defer { undoDirection = nil }
        action()
    }

    private static func shiftedPastes(_ values: [PastedValue], across edit: NSRange, replacementLength: Int) -> [PastedValue] {
        values.compactMap { value in
            if NSMaxRange(value.range) <= edit.location { return value }
            if value.range.location < NSMaxRange(edit) { return nil }
            var shifted = value
            shifted.range.location += replacementLength - edit.length
            return shifted
        }
    }

    private func updatePastedValues(from old: String) {
        let previous = presetPasteState ?? PasteState(input: old, values: pastedValues)
        presetPasteState = nil
        defer { pasteInput = input }

        // Match in the direction AppKit is travelling. The same text can occur at several
        // undo positions with different attachments, even on consecutive edits.
        if undoDirection == false, let index = pasteUndo.lastIndex(where: { $0.before.input == input }) {
            pastedValues = pasteUndo[index].before.values
            pasteRedo.insert(contentsOf: pasteUndo[index...], at: 0)
            pasteUndo.removeSubrange(index...)
            return
        }
        if undoDirection == true, let index = pasteRedo.firstIndex(where: { $0.after.input == input }) {
            pastedValues = pasteRedo[index].after.values
            pasteUndo.append(contentsOf: pasteRedo[...index])
            pasteRedo.removeSubrange(...index)
            return
        }

        if pasteInput != input, !pastedValues.isEmpty {
            let change = input.utf16.count - old.utf16.count
            let edit: NSRange
            if let editorEdit {
                let selected = editorEdit.range
                if selected.length > 0 || change >= 0 { edit = selected }
                else {
                    edit = NSRange(location: editorEdit.backspace ? max(0, selected.location + change) : selected.location,
                                   length: -change)
                }
            } else if undoDirection != nil {
                pastedValues = []
                return
            } else {
                let prefix = zip(old.utf16, input.utf16).prefix { $0 == $1 }.count
                let suffix = zip(old.utf16.dropFirst(prefix).reversed(), input.utf16.dropFirst(prefix).reversed()).prefix { $0 == $1 }.count
                edit = NSRange(location: prefix, length: old.utf16.count - prefix - suffix)
            }
            let length = edit.length + change
            pastedValues = length < 0 ? [] : Self.shiftedPastes(pastedValues, across: edit, replacementLength: length)
        }

        if undoDirection == nil {
            pasteRedo.removeAll()
            if !previous.values.isEmpty || !pastedValues.isEmpty {
                pasteUndo.append(PasteEdit(before: previous, after: PasteState(input: input, values: pastedValues)))
                if pasteUndo.count > 24 { pasteUndo.removeFirst() }
            }
        }
    }

    @discardableResult
    func copyFromKeyboard(hasSelection: Bool, beep: () -> Void) -> Bool {
        guard !hasSelection else { return false }
        if !copyAnswer() { beep() }
        return true
    }

    func removeChosenRecent() -> Bool {
        guard input.isEmpty, let index = recentSelection, !recent.isEmpty else { return false }
        var updated = history
        updated.entries.remove(at: index)
        saveHistory(updated)
        recentSelection = recent.isEmpty ? nil : min(index, recent.count - 1)
        return true
    }

    func clearRecent() {
        guard !recent.isEmpty else { return }
        var updated = history
        updated.entries.removeAll()
        saveHistory(updated)
        dismissRecentSelection()
    }

    private func saveHistory(_ updated: History) {
        history = updated
        guard let recentFile, !recentReadFailed else { return }
        do {
            if let permissions = try? FileManager.default.attributesOfItem(atPath: recentFile.path)[.posixPermissions] as? Int,
               permissions & 0o222 == 0 {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.createDirectory(at: recentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: recentFile, options: .atomic)
        } catch {
            Self.log.error("Could not save Recent: \(error.localizedDescription, privacy: .public)")
            let warning = "Couldn’t save Recent. Changes are kept for this session."
            if recentWarning != warning { recentWarning = warning }
        }
    }

    func submit() {
        if let row = selected(in: suggestions) {
            if case .recent(let entry) = row { reuse(entry) } else { acceptSuggestion(row) }
        } else if let query = targetQuery, !query.prefix.isEmpty, let row = tabSuggestion(in: suggestions),
                  case .form = row, acceptSuggestion(row) {
            return
        } else if let chosenRecent {
            reuse(chosenRecent)
        } else if pendingConversionSource != nil || presentedInput == input && exact?.draftTarget == true {
            evaluate(committingTarget: true)
        } else if !isDraftPrefix, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if input == presentedInput, exact != nil { keepAndClear(shownAnswer) }
            else if argumentHint == nil { submitWhenEvaluated = true }
        }
    }

    /// Recent keeps what you saw: 255 to hex keeps 0xFF.
    private var shownAnswer: Answer {
        if let summary = answerTooLarge { return Answer(text: summary) }
        return Answer(text: answer, approximate: approximate, tree: tree, logReading: logReading, wordSpans: wordSpans)
    }

    private func keepAndClear(_ answer: Answer) {
        let submitted = input
        replaceInput(input.startIndex..<input.endIndex, with: "") {
            guard input == submitted else { return false }
            holdPresentation()
            if keepRecent {
                var updated = history
                if let first = updated.entries.first, first.input == input {
                    updated.entries[0] = RecentEntry(input, answer, id: first.id, retained: recentPayload, pastedValues: recentPastes)
                } else {
                    updated.entries.insert(RecentEntry(input, answer, retained: recentPayload, pastedValues: recentPastes), at: 0)
                }
                if updated.entries.count > Self.recentLimit { updated.entries.removeLast() }
                saveHistory(updated)
            }
            if let pendingDefinitions { scope.definitions = pendingDefinitions }
            scope.ans = exact?.value
            return true
        }
    }

    var isFactoring: Bool { requestedForm == .factors || input.utf16.count <= Reading.previewLimit && Reading(input).factor }

    func title(for form: AnswerForm) -> String {
        if form == .base { return exact?.baseTitle ?? form.title }
        if form == .durationUnit { return exact?.value?.temporal?.durationUnit?.rawValue ?? form.title }
        if form == .binaryWidth { return exact?.machineWord?.title ?? form.title }
        return form.title
    }

    func formPhrase(_ form: AnswerForm, baseTitle: String? = nil) -> String {
        if form == .durationUnit, let unit = exact?.value?.temporal?.durationUnit { return "to " + unit.rawValue }
        if form == .mixedUnits, let units = exact?.mixedUnits { return "as " + units.phrase }
        if form == .base, let title = baseTitle ?? exact?.baseTitle { return "as " + title.lowercased() }
        if form == .binaryWidth, let word = exact?.machineWord { return "as " + word.phrase }
        if form == .collected, let variable = exact?.native?.collectVariable { return "as collected in " + variable }
        return form.phrase
    }

    func formTooltip(_ form: AnswerForm, baseTitle: String? = nil) -> String {
        let label = form == .base ? baseTitle ?? title(for: form) : title(for: form)
        return "\(label) — type “\(formPhrase(form, baseTitle: baseTitle))”"
    }

    /// A plain number to wrap at its digit groups, or code to wrap anywhere; nil for typeset answers.
    var longText: String? {
        if shownForm.isCode { return answer }
        if case .temporal(let text, _) = tree {
            if shownForm == .utc || shownForm == .offset {
                return text.replacing(/T|Z$|[+-][0-9]{2}:[0-9]{2}$/) {
                    "\u{200B}" + $0.0
                }
            }
            return text
        }
        if shownForm == .binaryWidth, let digits = Radix.displayParts(answer)?.digits {
            // Give long words line breaks between bytes while keeping the last byte with its radix.
            let count = digits.count
            return digits.enumerated().reduce(into: "") { text, element in
                if element.offset > 0, (count - element.offset).isMultiple(of: 8) { text += "\u{2009}" }
                text.append(element.element)
            } + "₂"
        }
        if case .integerResult(.sequence(let values))? = tree {
            return IntegerResult.sequence(values).text(numeral: MathView.grouped)
        }
        if case .text(let numeral)? = tree, exact?.isInteger == true { return numeral }
        if case .number(let v)? = tree, !v.contains("/"), !v.contains("¯"),
           v.wholeMatch(of: /[−-]?[\d.]+[Ee][+−-]?\d+/) == nil { return MathView.grouped(v) }
        return nil
    }

    private var displayedPrecision: FormRequest.Parameter? {
        shownForm == .decimal ? resolution?.requested?.parameter : nil
    }

    private var answerQualifications: String? {
        let source = answerStale ? nil : exact
        let scope = source?.bracketScope?.spoken
            ?? source?.searchRange.map { "searched " + $0.replacingOccurrences(of: "…", with: " to ") }
        let parameter = source?.native?.periodParameter.map { "\($0) is an integer" }
        let partial = source?.partialSolve == true ? "Other solutions may exist" : nil
        let estimate = if precisionSpeech == nil, source != nil, let note = baseNote,
                          note.hasPrefix("estimated error < ") { Self.speakNote(note) } else { nil as String? }
        let hasSlot = (!forms.isEmpty || !moreForms.isEmpty) && pendingConversionSource == nil || slotCondition != nil
        let measuredSpeech = source?.native?.measurement.map { measurement in
            let assignment: String? = if case .assign(let name, _)? = source?.intent { "Return sets " + name } else { nil }
            return ["standard uncertainty plus or minus " + MathNode.number(measurement.uncertainty).spoken,
                    measurementSource, assignment].compactMap { $0 }.joined(separator: ", ")
        }
        let slotNote = if hasSlot, source?.isAffineSystem != true, precisionSpeech == nil, shownForm != .code || slotCondition == nil,
                          let baseNote, baseNote != slotCondition, estimate == nil, scope == nil, parameter == nil, partial == nil {
            if shownForm == .binaryWidth, let word = source?.machineWord {
                Self.speakNote(baseNote.components(separatedBy: "  ·  ").map {
                    $0 == word.signedness ? "\(word.width)-bit \(word.signedness)" : $0
                }.joined(separator: "  ·  "))
            } else {
                measuredSpeech ?? spokenNormalTail ?? Self.speakNote(baseNote)
            }
        } else { nil as String? }
        let speech = [precisionSpeech, estimate, scope, parameter, partial, slotNote].compactMap { $0 } + (source?.spokenSolveAlternatives ?? [])
        return speech.isEmpty ? nil : speech.joined(separator: ", ")
    }

    private var precisionSpeech: String? {
        guard let speech = displayedPrecision?.precisionSpeech else { return nil }
        let rounded = resolution?.view?.normalTailNote == nil && lastGood?.answer.native?.roundedToZero == true
            ? speech + ", rounded to zero" : speech
        guard let baseNote, baseNote != slotCondition else { return rounded }
        return rounded + ", " + (spokenNormalTail ?? Self.speakNote(baseNote))
    }

    /// The existing form note, also used independently of the right slot.
    var note: String? {
        guard let label = displayedPrecision?.precisionLabel else { return baseNote }
        let zero = resolution?.view?.normalTailNote == nil && lastGood?.answer.native?.roundedToZero == true
            ? "rounded to zero" : nil
        return [baseNote, label, zero].compactMap { $0 }.joined(separator: "  ·  ")
    }

    var measurementSource: String? {
        guard let estimate = exact?.native?.measurement, let version = estimate.version, estimate.source != nil else { return nil }
        return version + " · NIST"
    }

    private var baseNote: String? {
        let tail = resolution?.view?.normalTailNote
        let certified = exact?.native?.certifiedSpectrum == true && approximate && !answerStale ? "certified" : nil
        let signedness = shownForm == .binaryWidth ? exact?.machineWord?.signedness : nil
        if case let .assign(name, _)? = exact?.intent, presentedInput == input {
            let assignment = "↩ sets \(name)"
            let reading = exact?.note.flatMap { note -> String? in
                guard note.hasPrefix("Read as ") || note.hasPrefix("Today is ") || exact?.native?.measurement != nil else {
                    return nil
                }
                let suffix = " · " + assignment
                return note.hasSuffix(suffix) ? String(note.dropLast(suffix.count)) : note
            }
            return [tail ?? reading, certified, signedness, assignment].compactMap { $0 }.joined(separator: "  ·  ")
        }
        if let signedness { return signedness }
        if answerTooLarge != nil { return nil }
        if exact?.isBracketedSolve == true || exact?.native?.kind == .closedSum { return exact?.note }
        if shownForm.isCode {
            let provenance = exact.flatMap { answer in
                answer.value?.temporal != nil || answer.usedNumericalFallback ? answer.note : nil
            }
            if shownForm == .code {
                let language = shownLanguage.map { "in \($0.rawValue)" }
                let notes = [language, tail ?? provenance, certified].compactMap { $0 }
                return notes.isEmpty ? nil : notes.joined(separator: "  ·  ")
            }
            if let provenance { return provenance }
        }
        if let tail { return tail }
        if let certified { return certified }
        if shownForm == .augmentedRREF { return nil }
        if exact?.isPolynomial == true { return lastGood?.answer.conditionText }
        if !shownForm.isCode, let note = exact?.note, !(shownForm == .decimal && note.hasPrefix("≈ ")) {
            return MathView.grouped(lastGood?.answer.note ?? note)
        }
        return switch shownForm {
        case .code: shownLanguage.map { "in \($0.rawValue)" }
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

    private var visibleConditions: [Condition] {
        guard !answerStale else { return [] }
        return lastGood?.answer.visibleConditions ?? []
    }

    var slot: String? {
        let condition = slotCondition
        if shownForm == .code, let condition, let shownLanguage {
            return "in \(shownLanguage.rawValue)  ·  without \(condition)"
        }
        let details = [condition, note == condition ? nil : note].compactMap { $0 }
        return details.isEmpty ? nil : details.joined(separator: "  ·  ")
    }

    private var slotCondition: String? {
        !answerStale && answerTooLarge == nil ? lastGood?.answer.conditionText : nil
    }

    private var spokenSlotCondition: String? {
        guard let visible = slotCondition else { return nil }
        let spoken = visible == "Original denominators must be nonzero"
            ? "original denominators nonzero" : visibleConditions.map(\.spokenRestriction).joined(separator: ", ")
        if shownForm == .code, let shownLanguage { return "In \(shownLanguage.rawValue), condition omitted: \(spoken)" }
        return "for " + spoken
    }

    private var spokenNormalTail: String? {
        guard let displayed = resolution?.view?.normalTailNote, let tail = exact?.native?.normalTail,
              let relation = tail.firstMatch(of: #/ (≈|≤) /#) else { return nil }
        let sign = relation.1 == "≈" ? " approximately " : " at most "
        let speech = tail[..<relation.range.lowerBound] + sign
            + MathNode.number(String(tail[relation.range.upperBound...])).spoken
        return baseNote.map { Self.speakNote($0.replacingOccurrences(of: displayed, with: speech)) } ?? speech
    }

    private static func speakNote(_ note: String) -> String {
        if note.hasPrefix("0 for ") {
            return "zero for " + note.dropFirst("0 for ".count).replacingOccurrences(of: " < ", with: " less than ")
        }
        if note.hasPrefix("↩ ") { return "Return " + note.dropFirst(2) }
        if note.hasPrefix("estimated error < ") {
            return "estimated error less than " + MathNode.number(String(note.dropFirst("estimated error < ".count))).spoken
        }
        return note
    }

    var answerStale: Bool { !answer.isEmpty && presentedInput != input && (status ?? pendingStatus)?.isError == true }

    var answerTooLarge: String? {
        let digits = exact?.decimalDigitCount ?? lastGood?.answer.decimalDigitCount ?? 0
        return Self.largeAnswerSummary(answer, digits: digits)
    }

    static func largeAnswerSummary(_ text: String, digits: Int) -> String? {
        let length = text.utf8.count
        guard length > 20_000 else { return nil }
        let numeral = digits > 20_000 && length <= digits + 3
        let count = numeral ? digits : text.count
        return "Too large to show · \(MathView.grouped(String(count))) \(numeral ? "digits" : "characters")"
    }

    static func compactValue(_ answer: Answer) -> String? {
        if let rows = answer.tree?.matrixRows, let columns = rows.first {
            return "\(rows.count)×\(columns.count) matrix"
        }
        if let summary = largeAnswerSummary(answer.text, digits: answer.decimalDigitCount) { return summary }
        if answer.decimalDigitCount > 12, let digits = answer.text.firstIndex(where: \.isNumber) {
            let prefix = answer.text[digits...].prefix(4)
            return answer.text[..<digits] + prefix.prefix(1) + "." + prefix.dropFirst() + "E\(answer.decimalDigitCount - 1)"
        }
        if answer.text.count > 28 { return answer.text.prefix(27) + "…" }
        return nil
    }

    var plotNote: String? { plot == nil ? nil : exact?.note ?? lastGood?.answer.note }

    var plot: [PlotSeries]? {
        if case .plot(let curves) = tree { return curves }
        return nil
    }

    func warmUp() {
        Task { _ = await engine.evaluate("0") }   // loads libqalculate's definitions before the first keystroke
    }

    private var pendingConversionSource: String? {
        if draftTarget?.input == input { return draftTarget?.source }
        return Reading.pendingConversionSource(in: input)
    }

    private func needsFullTarget(_ query: Completion, after answer: Answer) async -> Bool {
        guard case .target(let source, let prefix) = query, !prefix.isEmpty,
              !answer.isError, !answer.stopped, !answer.isBusy else { return false }
        if answer.wordSpans.contains(where: { $0.kind == .formWord }) { return true }
        if let temporal = answer.value?.temporal {
            let isTimeUnit = temporal.kind == .duration && ElapsedDuration.Unit(word: prefix[...]) != nil
            return isTimeUnit || Words.target(prefix[...]) != nil || !query.partialForm && !query.unitMatches.contains {
                temporal.kind == .duration && ElapsedDuration.Unit(word: $0.symbol[...]) != nil
            }
        }
        let target = Reading.trimmed(prefix[...])
        if Reading.isTemperatureTarget(target, after: source[...]) { return true }
        if query.formAlias {
            return !query.formMatches(kind: answer.kind)
        }
        guard answer.isQuantity, let value = answer.value else {
            guard query.partialForm else { return true }
            guard UnitChoice.choices.contains(where: { $0.symbol == target }) else { return false }
            let offers = Resolver.offers(for: answer, code: Resolver.availableCode(for: answer, language: codeLanguage))
            return !query.formMatches((offers.row + offers.named + offers.equivalent).map(\.id),
                                      kind: answer.kind)
        }
        switch await engine.targetWord(String(target)) {
        case .unknown: return false
        case .other:
            let offers = Resolver.offers(for: answer, code: Resolver.availableCode(for: answer, language: codeLanguage))
            return !query.formMatches((offers.row + offers.named + offers.equivalent).map(\.id),
                                      kind: answer.kind)
        case .unit: break
        }
        let extensions = query.unitMatches.filter { $0.symbol != target }
        guard !extensions.isEmpty else { return true }
        let written = await engine.previewUnit(String(target), of: value, math: math)
        if !written.isError, !written.text.isEmpty { return true }
        for unit in extensions where !Task.isCancelled {
            let answer = await engine.previewUnit(unit.symbol, of: value, math: math)
            if !answer.isError, !answer.text.isEmpty { return false }
        }
        return !Task.isCancelled
    }

    /// Re-evaluates on every edit; a newer edit cancels the one still running.
    func evaluate(continuing: Bool = false, preservingSelection: Bool = false, committingTarget: Bool = false,
                  typingAlias: Bool = false, announcingForm: Bool = false) {
        cancelFormAnnouncement()
        revision &+= 1
        let generation = revision
        evaluation?.cancel()
        progress?.cancel()
        if committingTarget { invalidateTargets() }
        pendingStatus = nil
        pendingForm = nil
        let resume = continuing && canKeepGoing ? recovery : nil
        if !continuing { recovery = nil; partialDigits = nil }
        let typed = input
        let options = math
        let bindings = scope.bindings
        let query = !committingTarget && !isComposing ? Completion.atEnd(of: typed) : nil
        let candidate: Completion?
        if case .target(let source, let prefix)? = query, let query, !query.canonicalTarget,
           prefix.isEmpty || query.partialForm || query.unitMatches.contains(where: { $0.symbol != prefix }) ||
            (typingAlias || draftTarget?.input == typed) && query.formAlias {
            draftTarget = (typed, source)
            candidate = query
        } else {
            draftTarget = nil
            candidate = nil
        }
        let expression = committingTarget ? typed : pendingConversionSource ?? typed
        if expression != presentedInput { settledWords = nil }
        let sourceLength = expression.utf16.count
        let pastes = pastedValues.filter {
            $0.range.location >= 0 && $0.range.location <= sourceLength && $0.range.length > 0 &&
            $0.range.length <= sourceLength - $0.range.location
        }
        let pasted = pastes.count == 1 && pastes[0].range == NSRange(location: 0, length: expression.utf16.count) ? pastes[0] : nil
        let end = expression.last { !$0.isWhitespace }
        let newExpression = expression != presentedInput
        if newExpression { clear() }
        guard let end else {
            finishDraft()
            clear()
            lastSpokenForm = nil
            if expression.allSatisfy(\.isWhitespace) { lastGood = nil }
            requestedForm = .exact
            evaluationStatus = nil
            return
        }
        // A standalone completion prefix has no finished expression to validate yet.
        if isDraftPrefix {
            finishDraft()
            evaluationStatus = nil
            submitWhenEvaluated = false
            return
        }
        // Leave an empty argument slot quiet while its hint is open. Engine checks actual arguments.
        if "(,[".contains(end), completionChoice != .dismissed, Completion.hint(in: expression[...]) != nil {
            restoreDraftPlot(for: expression)
            finishDraft()
            evaluationStatus = nil
            submitWhenEvaluated = false
            return
        }

        switch evaluationStatus {
        case .working?, .workingForm?, .stopped?: evaluationStatus = nil
        default: break
        }
        let alternate = !newExpression && exact != nil && requestedForm != shownForm &&
            (requestedForm == .factors || requestedForm.isPolynomial ||
             requestedForm.id.isPhaseView || requestedForm.id.isNamedRewrite) ? requestedForm : nil
        pendingForm = alternate
        if continuing {
            statusInput = typed
            evaluationStatus = alternate.map { .workingForm(title(for: $0)) } ?? .working
        }
        #if DEBUG
        let hold = alternate == heldFormWork?.form ? heldFormWork?.hold : nil
        if hold != nil { heldFormWork = nil }
        #else
        let hold: FlintHold? = nil
        #endif
        let deadline = holdDeadline ?? .now + .milliseconds(150)
        let progress = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, revision == generation else { return }
            // A conversion can start a follow-up evaluation before it publishes.
            // Keep the floor across that handoff and through a delayed diagnostic.
            if progressCardHeight == nil, lastGood != nil { progressCardHeight = cardHeight }
            release()
            statusInput = typed
            evaluationDiagnostic = nil
            evaluationStatus = alternate.map { .workingForm(title(for: $0)) } ?? .working
            #if DEBUG
            E2E.viewRecorder?.startedWork()
            #endif
        }
        self.progress = progress
        evaluation = Task {
            defer {
                progress.cancel()
                if revision == generation {
                    pendingForm = nil
                    progressCardHeight = nil
                    release()
                }
            }
            guard !Task.isCancelled, revision == generation else { return }
            var exact: Answer
            var evaluationSource = expression
            var evaluationBindings = bindings
            var pastedBindings: [String: EngineValue] = [:]
            var restoredFullLine = false
            if !committingTarget, expression == presentedInput, let existing = self.exact { exact = existing }
            else if let pasted, let restored = await engine.replay(pasted.payload, math: options) {
                guard !Task.isCancelled, revision == generation else { return }
                exact = restored
                restoredFullLine = true
            } else {
                if let pasted {
                    evaluationSource = pasted.fallback
                } else if !pastes.isEmpty {
                    var prefix = "SangiPasted"
                    while expression.contains(prefix) || evaluationBindings.keys.contains(where: { $0.hasPrefix(prefix) }) { prefix += "_" }
                    for paste in pastes.sorted(by: { $0.range.location > $1.range.location }) {
                        guard let range = Range(paste.range, in: evaluationSource) else { continue }
                        if let native = await engine.restore(paste.payload) {
                            let name = prefix + String(paste.range.location)
                            pastedBindings[name] = native
                            evaluationBindings[name] = native
                            evaluationSource.replaceSubrange(range, with: "(\(name))")
                        } else {
                            evaluationSource.replaceSubrange(range, with: "(\(paste.fallback))")
                        }
                        guard !Task.isCancelled, revision == generation else { return }
                    }
                }
                exact = await engine.evaluate(evaluationSource, bindings: evaluationBindings, captureValue: true, previewAssignment: true,
                                              diagnosticInput: typed, canonical: true, resuming: resume?.checkpoint, math: options,
                                              allowPartialTargets: !committingTarget)
            }
            if let candidate, await needsFullTarget(candidate, after: exact) {
                guard !Task.isCancelled, revision == generation else { return }
                evaluate(committingTarget: true)
                refreshTargets()
                return
            }
            await waitForQuiet()
            guard !Task.isCancelled, revision == generation else { return }
            if exact.stopped { return halt(exact, source: expression, key: workKey, preserve: false) }
            if exact.isBusy {
                return busy(preserve: false)
            }
            if exact.unfinished {
                submitWhenEvaluated = false
                restoreDraftPlot(for: expression)
                return await say(nil)
            }
            if let outcome = Status.mathematicalOutcome(exact) {
                submitWhenEvaluated = false
                clear()
                lastGood = nil
                release()
                progress.cancel()
                return await say(.info(AttributedString(outcome.message)), exact.diagnostic)
            }
            if (exact.isUndecidable || exact.isUndefinedMatrixOperation || exact.isInconclusivePrimeSearch ||
                exact.message?.hasPrefix("Diverges at ") == true ||
                (exact.native?.kind == .congruence && exact.native?.coverage == .provedEmpty)),
               let message = exact.message {
                submitWhenEvaluated = false
                clear()
                lastGood = nil
                release()
                progress.cancel()
                return await say(.info(AttributedString(message)))
            }
            var next = exact.isUndefinedComparison ? nil
                : exact.message.flatMap {
                    Status.from($0, isError: exact.isError || exact.isAffineSystem && exact.text.isEmpty, input: typed)
                }
            var diagnostic = exact.diagnostic
            if let pasted, !restoredFullLine, let annotation = Reading.conditionAnnotation(in: pasted.fallback) {
                diagnostic = annotation.diagnostic(in: typed)
            }
            // ⌘↩ on a reading toggles: the rewritten input keeps a row that offers the first reading back, over any other reading.
            if next == nil && diagnostic == nil || diagnostic?.isReading == true, !exact.isError, let readingToggle,
               readingToggle.input == typed, let message = readingToggle.back.message {
                next = .info(AttributedString(message))
                diagnostic = readingToggle.back
            }
            if submitWhenEvaluated, exact.draftTarget {
                submitWhenEvaluated = false
                evaluate(committingTarget: true)
                return
            }
            if typed == evaluationSource, typed == expression, !exact.draftTarget {
                settledWords = (typed, exact.wordSpans)
            }
            if next?.isError == true || exact.text.isEmpty {
                submitWhenEvaluated = false
                restoreLastGood()
                progress.cancel()
                return await say(next, diagnostic)
            }
            let source: String
            if case let .assign(name, rhs) = exact.intent {
                source = String(rhs)
                if expression == typed, expression != presentedInput {
                    let updated = await scope.updating(name, source: source, answer: exact, using: engine,
                                                       math: options, captured: pastedBindings)
                    guard !Task.isCancelled, revision == generation else { return }
                    guard let updated else {
                        submitWhenEvaluated = false
                        restoreLastGood()
                        progress.cancel()
                        return await say(.error(AttributedString("This definition cannot update its dependents")))
                    }
                    pendingDefinitions = updated
                }
            } else { source = evaluationSource }
            if restoredFullLine, let pasted, let form = AnswerForm(idOrLegacyAlias: pasted.payload.form.rawValue),
               form.isRewrite, !exact.isPolynomial {
                exact.typed = form
            }
            let authored = exact.authoredForm
            let defaultSelection = Resolver.defaultSelection(for: exact)
            let exactChoice = Resolver.exactChoice(for: exact)
            if newExpression, !continuing, !preservingSelection {
                if let authored, Resolver.requestedForm(authored.id, for: exact) != authored.id {
                    requestedForm = exactChoice
                } else { requestedForm = authored ?? defaultSelection.form }
            }
            if restoredFullLine, let pasted, let form = AnswerForm(idOrLegacyAlias: pasted.payload.form.rawValue) {
                requestedForm = if exact.isInteger && form == .factored { .factors }
                    else if form == .exact || pasted.showsDecodedInteger == true { exactChoice }
                    else { form }
            }
            let language = exact.codeLanguage ?? codeLanguage
            let code = Resolver.availableCode(for: exact, language: language)
            var available = Resolver.offers(for: exact, code: code, requested: requestedForm.id)
            if let pasted, restoredFullLine || expression == presentedInput,
               let form = AnswerForm(idOrLegacyAlias: pasted.payload.form.rawValue), !available.contains(form) {
                switch form {
                case .decimal where exact.isReal, .latex where exact.tree != nil, .code where code != nil,
                     .scientific where exact.isReal: available.named.append(form)
                default: break
                }
            }
            #if DEBUG
            if let launchForm {
                let id = Resolver.requestedForm(launchForm, for: exact)
                let launchOffers = Resolver.offers(for: exact, code: code, requested: id)
                if let form = (launchOffers.row + launchOffers.named + launchOffers.equivalent).first(where: { $0.id == id }) {
                    requestedForm = form
                    available = launchOffers
                }
                self.launchForm = nil
            }
            #endif
            var selected = available.contains(requestedForm) || requestedForm == .binaryWidth && exact.machineWord != nil
                ? requestedForm : defaultSelection.form
            let precision: FormRequest.Parameter? = if selected == .decimal {
                exact.precision ?? (restoredFullLine || expression == presentedInput ? pasted?.payload.precision : nil)
            } else { nil }
            let setting = precision.flatMap { Resolver.acceptsPrecision(exact) ? $0 : nil }
            if (precision != nil && setting == nil || exact.value?.temporal != nil && exact.precision != nil),
               !exact.isUndefinedComparison {
                selected = defaultSelection.form
                next = .warning(AttributedString(Resolver.unavailablePrecision(for: exact)))
                if diagnostic?.isReading == true { diagnostic = nil }
            }
            // A form warning outranks a reading.
            if next == nil || diagnostic?.isReading == true, !exact.isUndefinedComparison, let written = exact.writtenForm,
               written != .decimal, written != .binaryWidth, !available.contains(id: Resolver.requestedForm(written, for: exact)) {
                next = .warning(AttributedString(Resolver.unavailable(written, source: exact, language: language)))
                diagnostic = nil
            }

            let key = WorkKey(input: typed, form: requestedForm, math: selected == .decimal ? math : options, bindings: bindings)
            let automaticRule: SelectionRule? = if let payload = pasted?.payload,
                restoredFullLine || expression == presentedInput, payload.form == selected.id {
                payload.automaticRule
            } else if selected == defaultSelection.form && authored != selected {
                defaultSelection.rule
            } else { nil }
            var displayRequest = setting.map { FormRequest(.decimal, parameter: $0) }
            let automatic = automaticRule.flatMap { DefaultSelection(form: selected, rule: $0).formatRequest }
            let radix = if selected == .base { exact.numericRadixRequest }
                else if selected.id.isNumericRadix { FormRequest(selected.id) }
                else { nil as FormRequest? }
            let machine = if selected == .binaryWidth, let word = exact.machineWord {
                FormRequest(.binaryWidth, parameter: .machineWord(word))
            } else { nil as FormRequest? }
            let mixedUnits = selected == .mixedUnits ? exact.mixedUnitsRequest ?? FormRequest(.mixedUnits) : nil
            let usesRetainedView = selected.id.isTemporal || selected.isNumberView || selected == .dms || selected.id.isAngleScale || selected.id.isPhaseView ||
                (selected.isRewrite && !exact.isPolynomial) ||
                selected == .augmentedRREF || selected == .coefficients || selected == .inequality ||
                (exact.isBracketedSolve && (selected == .decimal || selected == .scientific)) ||
                (selected == .decimal && (exact.native?.offers.rectangular == true || exact.matrixForm == .rref))
            let retainedRequest = displayRequest ?? automatic ?? radix ?? machine ?? mixedUnits ?? (usesRetainedView ? FormRequest(selected.id) : nil)
            var shown = exact
            switch selected {
            case .exact, .fraction, .rectangular, .rref, .basis, .residues, .solutions, .intervals, .series, .equation: break
            case .factored where exact.native?.kind == .closedSum: break
            case .decimal where exact.native?.measurement != nil || exact.isBracketedSolve && exact.retainedFidelity == .estimate: break
            case let form where form.isIntegerView:
                shown = exact.displayingIntegerForm(form) ?? exact
            case let form where form == exact.polynomialForm: break
            case _ where retainedRequest != nil && exact.value != nil:
                if let retainedRequest, let value = exact.value {
                    let formatted = displayRequest == nil && automatic != nil
                        ? await engine.formatAutomatic(retainedRequest, value: value, math: math)
                        : await engine.format(retainedRequest, value: value, math: math)
                    guard !Task.isCancelled, revision == generation else { return }
                    if formatted.stopped { return halt(formatted, source: expression, key: key, preserve: alternate != nil) }
                    if formatted.isBusy { return busy(preserve: alternate != nil) }
                    if machine != nil, formatted.isError || formatted.text.isEmpty {
                        submitWhenEvaluated = false
                        restoreLastGood()
                        progress.cancel()
                        let message = formatted.message ?? "Couldn't format this binary word"
                        let range = exact.wordSpans.last { $0.kind == .formWord }.flatMap { Range($0.range, in: typed) }
                        return await say(.error(AttributedString(message)), .issue(message, in: typed, on: range))
                    }
                    if formatted.isError || formatted.text.isEmpty {
                        if radix != nil {
                            available.named.removeAll { $0 == selected }
                            selected = exactChoice
                        } else if selected.id.isPhaseView, alternate != nil {
                            requestedForm = shownForm
                            progress.cancel()
                            return await say(formatted.message.map { .warning(AttributedString($0)) })
                        } else { selected = defaultSelection.form }
                        displayRequest = nil
                        if let message = formatted.message {
                            next = .warning(AttributedString(message))
                            if diagnostic?.isReading == true { diagnostic = nil }
                        }
                    } else {
                        if radix != nil || machine != nil || mixedUnits != nil { displayRequest = retainedRequest }
                        if case .base(let base) = radix?.parameter { exact.verifiedFractionRadix = base }
                        if machine != nil {
                            exact.verifiedMachineWord = true
                            if !available.contains(.binaryWidth) {
                                available.row.append(.binaryWidth)
                                available.order.append(.binaryWidth)
                            }
                        }
                        shown = formatted
                        if shown.native?.roundedToZero == true, exact.isReal, !available.contains(.scientific) {
                            available.named.append(.scientific)
                        }
                    }
                }
            case .decimal where !exact.hasDecimal && !exact.approximate && pasted?.payload.form != .decimal: break
            case .decimal where defaultSelection.rule == .canonical && defaultSelection.form == .decimal &&
                authored != .decimal && exact.note == nil && pasted?.payload.form != .decimal:
                break
            case .latex:
                let latex = exact.tree?.latex ?? exact.text
                let includeConditions = !exact.visibleConditions.isEmpty && exact.native?.kind != .closedSum
                shown = Answer(text: includeConditions ? AnswerForm.conditionedLatex(latex) : latex,
                               approximate: exact.approximate, conditions: exact.conditions)
            case .code:
                shown = Answer(text: code ?? exact.text, approximate: exact.approximate, codeLanguage: language,
                               conditions: exact.conditions.map { condition in
                                   var condition = condition
                                   condition.vanished = true
                                   return condition
                               })
            case let other:
                let captured: EngineValue? = if exact.native?.certifiedSpectrum == true, other == .decimal {
                    exact.value
                } else if !exact.isPolynomial, exact.isReal, !exact.isQuantity, !exact.isSolve,
                                                exact.note == nil || exact.note?.hasPrefix("estimated error < ") == true {
                    exact.value
                } else { nil }
                let formatSource = if captured == nil { source }
                    else if other == .base, let title = exact.baseTitle { "0 to " + title.lowercased() }
                    else { "" }
                let formatMath = if other == .decimal {
                    authored == .decimal || exact.native?.exactErf == true
                        ? Resolver.decimalPreviewMath(for: exact, math: math) : math
                } else { options }
                if other == .decimal, exact.retainedFidelity == .enclosure, exact.native?.certifiedSpectrum == true {
                    // The retained boxes already arrive in their rounded view.
                    shown = exact
                } else if other.isRadix, let value = exact.value, exact.isInteger,
                   other != .base || exact.radixRequest?.parameter != nil {
                    let request = other == .base ? exact.radixRequest ?? FormRequest(.base) : FormRequest(other.id)
                    shown = await engine.format(request, value: value, math: formatMath)
                } else if other.isPolynomial, exact.isPolynomial, let value = exact.value {
                    shown = await engine.format(FormRequest(other.id), value: value, math: formatMath,
                                                resuming: resume?.key == key ? resume?.checkpoint : nil, hold: hold)
                } else if !pastes.isEmpty, let value = exact.value, other != .base {
                    shown = await engine.format(FormRequest(other.id), value: value, math: formatMath,
                                                resuming: resume?.key == key ? resume?.checkpoint : nil, hold: hold)
                } else {
                    shown = await engine.evaluate(formatSource, form: other, bindings: captured == nil ? evaluationBindings : [:],
                                                  captureValue: other == .factors || other.isPolynomial, diagnosticInput: typed,
                                                  resuming: resume?.key == key ? resume?.checkpoint : nil,
                                                  formatting: captured, math: formatMath, preview: !newExpression, hold: hold)
                }
                guard !Task.isCancelled, revision == generation else { return }
                if shown.stopped { return halt(shown, source: expression, key: key, preserve: alternate != nil) }
                if shown.isBusy {
                    return busy(preserve: alternate != nil)
                }
                if let message = shown.message, let status = Status.from(message, isError: shown.isError, input: typed) {
                    next = status
                    diagnostic = shown.diagnostic
                }
                if next?.isError == true || shown.text.isEmpty {
                    submitWhenEvaluated = false
                    if alternate == nil { restoreLastGood() }
                    else { requestedForm = shownForm }
                    pendingForm = nil
                    progress.cancel()
                    return await say(next, diagnostic)
                }
            }
            let publishing = Engine.signposts.beginInterval("Publish answer", id: Engine.signposts.makeSignpostID())
            let formChanged = shownForm != selected
            if shown.conditions.isEmpty { shown.conditions = exact.conditions }
            if shownForm != selected || answer != shown.text { copied = false }
            self.exact = exact
            recovery = nil
            partialDigits = nil
            pendingForm = nil
            shownLanguage = shown.codeLanguage
            presentedInput = expression
            if newExpression || committingTarget {
                settledReading = if typed == expression, !exact.draftTarget {
                    InputSyntax.accessibilityReading(typed, spans: evaluationSource == typed ? exact.wordSpans : [],
                                                     logReading: exact.logReading, isQuantity: exact.isQuantity,
                                                     variables: Set(variables.map(\.name)), caretIsXOR: math.caretIsXOR)
                } else { nil }
            }
            shownForm = selected
            let explicitEquivalent = available.equivalent.contains(selected) ? selected : authored
            resolution = Resolver.presentation(source: exact, shown: shown, form: selected,
                                               offers: available.selecting(explicitEquivalent),
                                               input: EvaluationInput(expression, request: displayRequest ?? authored.map { FormRequest($0.id) },
                                                                      math: options, codeLanguage: language),
                                               rule: automatic?.form == selected.id ? automaticRule ?? .canonical
                                                   : authored != nil ? .explicit : .canonical)
            answer = shown.text
            approximate = shown.approximate
            tree = shown.tree
            lastGood = (shown, selected)
            progress.cancel()
            release()
            Engine.signposts.endInterval("Publish answer", publishing)
            if submitWhenEvaluated, typed == expression, !exact.draftTarget {
                submitWhenEvaluated = false
                keepAndClear(shownAnswer)
                if input != typed { return }
            }
            if typed == expression, !exact.draftTarget {
                let authoredSelection = !restoredFullLine && !exact.formConflict && authored == selected
                    && (precision == nil || setting != nil)
                if announcingForm && formChanged || authoredSelection && (newExpression || committingTarget) {
                    announceSettledForm(selected)
                } else if !authoredSelection && (newExpression || formChanged) {
                    lastSpokenForm = nil
                }
            }
            await say(next, diagnostic)
        }
    }

    /// Stop retires the publication generation while the engine cancels its work.
    func stop() -> Bool {
        guard status?.isWorking == true || pendingForm != nil else { return false }
        cancelFormAnnouncement()
        revision &+= 1
        evaluation?.cancel()
        progress?.cancel()
        invalidateTargets()
        progressCardHeight = nil
        submitWhenEvaluated = false
        pendingForm = nil
        recovery = nil
        if presentedInput == input, !answer.isEmpty { requestedForm = shownForm }
        else {
            partialDigits = nil
            clear()
        }
        release()
        statusInput = input
        evaluationDiagnostic = nil
        evaluationStatus = .stopped("Stopped")
        return true
    }

    private func halt(_ partial: Answer, source: String, key: WorkKey, preserve: Bool) {
        submitWhenEvaluated = false
        pendingForm = nil
        recovery = Recovery(key: key, checkpoint: partial.checkpoint ?? (partial.resumable ? partial.value : nil))
        partialDigits = partial.note
        if !preserve {
            clear()
            answer = partial.text
            approximate = partial.approximate
            tree = partial.tree
            presentedInput = source
            resolution = Resolver.presentation(source: partial, shown: partial, form: .exact, offers: FormOffers(),
                                               input: EvaluationInput(source, math: key.math))
        }
        statusInput = input
        evaluationDiagnostic = nil
        evaluationStatus = .stopped("Stopped after 30 s")
    }

    private func busy(preserve: Bool) {
        submitWhenEvaluated = false
        pendingForm = nil
        recovery = nil
        if preserve { requestedForm = shownForm }
        else { restoreLastGood() }
        statusInput = input
        evaluationDiagnostic = nil
        evaluationStatus = .info(AttributedString("Busy with an earlier calculation"))
    }

    private func restoreDraftPlot(for expression: String) {
        if case .plot = lastGood?.answer.tree,
           expression.prefixMatch(of: /\s*plot(?:\s|\()/.ignoresCase()) != nil {
            restoreLastGood(releasing: false)
        }
    }

    private func waitForQuiet() async {
        if let quietUntil, let holdDeadline {
            try? await Task.sleep(until: min(quietUntil, holdDeadline), clock: .continuous)
        }
    }

    private func finishDraft() {
        evaluation = Task {
            await waitForQuiet()
            if !Task.isCancelled {
                progressCardHeight = nil
                release()
            }
        }
    }

    private func holdPresentation() {
        guard held == nil else { return }
        if quietUntil == nil { cardHeight = measureCardHeight?() }
        var previous = shown
        previous.long = previous.summary == nil ? longText : nil
        held = previous
        holdDeadline = .now + .milliseconds(150)
    }

    private func release() {
        holdDeadline = nil
        held = nil
    }

    private func clear() {
        exact = nil
        pendingDefinitions = nil
        presentedInput = nil
        settledReading = nil
        answer = ""
        shownForm = .exact
        resolution = nil
        approximate = false
        tree = nil
        copied = false
    }

    private func restoreLastGood(releasing: Bool = true) {
        clear()
        if releasing { release() }
        if let lastGood {
            answer = lastGood.answer.text
            approximate = lastGood.answer.approximate
            tree = lastGood.answer.tree
            shownForm = lastGood.form
            shownLanguage = lastGood.answer.codeLanguage
        }
    }

    /// A new message waits a quarter second, so half-typed input doesn't flash; one already showing updates at once.
    private func say(_ next: Status?, _ diagnostic: InputDiagnostic? = nil) async {
        switch evaluationStatus {
        case .error?, .warning?, .info?:
            statusInput = input
            evaluationDiagnostic = diagnostic
            evaluationStatus = next
        default:
            evaluationStatus = nil
            guard let next else { return }
            let expression = input
            statusInput = expression
            evaluationDiagnostic = diagnostic
            pendingStatus = next
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled, input == expression {
                statusInput = expression
                evaluationDiagnostic = diagnostic
                evaluationStatus = next
                pendingStatus = nil
            }
        }
    }

    /// ⇥ and ⇧⇥ step through the forms, wrapping around.
    func cycleForm(by step: Int) -> Bool {
        guard !isUnfinished, input == presentedInput, !forms.isEmpty else { return false }
        if exact?.value?.temporal != nil, forms.count == 1, moreForms.isEmpty { return false }
        let current = forms.contains(requestedForm) || moreForms.contains(requestedForm) ? requestedForm : shownForm
        if let index = forms.firstIndex(of: current) {
            select(forms[(index + step + forms.count) % forms.count], announce: true)
        } else {
            select(step > 0 ? forms[0] : forms[forms.count - 1], announce: true)
        }
        return true
    }

    #if DEBUG
    func selectForLaunch(_ id: FormID) {
        launchForm = id
        if let form = AnswerForm(idOrLegacyAlias: id.rawValue) { select(form) }
    }
    #endif

    func select(_ form: AnswerForm, announce: Bool = false) {
        guard pendingForm != form, shownForm != form || requestedForm != form else { return }
        if pendingForm == nil, form != .factors, !form.isPolynomial { holdPresentation() }
        requestedForm = form
        evaluate(preservingSelection: true, announcingForm: announce)
    }

    /// Esc steps down from a choice to the input to the panel.
    func escape(close: () -> Void) {
        if isSearchingHelp { setHelpPage(.basics); return }
        if helpIsOpen { helpIsOpen = false; return }
        if dismissCompletionSurface() { return }
        if recentSelection != nil { dismissRecentSelection() }
        else if input.isEmpty { close() }
        else { replaceInput(input.startIndex..<input.endIndex, with: "") }
    }

    @discardableResult
    func dismissCompletionSurface() -> Bool {
        if highlightedSuggestion != nil || argumentHint != nil {
            if exact == nil { holdPresentation() }
            dismissSuggestions()
            if exact == nil { evaluate() }
            return true
        }
        return false
    }

    private func dismissSuggestions() {
        completionChoice = .dismissed
        refreshTargets()
    }

    func rejectPaste(_ message: String) {
        cancelFormAnnouncement()
        revision &+= 1
        evaluation?.cancel()
        progress?.cancel()
        progressCardHeight = nil
        release()
        pendingForm = nil
        recovery = nil
        partialDigits = nil
        pendingStatus = nil
        evaluationDiagnostic = nil
        statusInput = input
        evaluationStatus = .error(AttributedString(message))
    }

    @discardableResult
    func copyAnswer() -> Bool {
        guard canCopyResult else { return false }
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
            guard let copyText else { return false }
            let item = retainedPayload.map { ResultClipboard(text: copyText, payload: $0) } ?? ResultClipboard(text: copyText)
            guard writeCopy(item) else { return false }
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

    private func writeCopy(_ item: ResultClipboard? = nil, png: Data? = nil) -> Bool {
        #if DEBUG
        if let e2eClipboard {
            if let png { e2eClipboard.writeImage(png); return true }
            return item.map { e2eClipboard.write($0.text, data: $0.data) } ?? false
        }
        #endif
        let pasteboard = NSPasteboard.general
        if let png {
            pasteboard.clearContents()
            return pasteboard.setData(png, forType: .png)
        }
        return item?.write(to: pasteboard) ?? false
    }

    private var recentPastes: [PastedValue]? {
        if case .assign? = exact?.intent, !pastedValues.isEmpty { return pastedValues }
        return nil
    }

    private var recentPayload: ResultClipboard.Payload? {
        if case .assign? = exact?.intent { return nil }
        return retainedPayload
    }

    private var retainedPayload: ResultClipboard.Payload? {
        guard let exact, let snapshot = exact.value?.snapshot else { return nil }
        let source = exact.value?.temporal?.source ?? exact.native?.measurement?.copy ?? exact.displayingIntegerForm(.number)?.text
            ?? exact.tree?.exactCopy(.plain, caretIsXOR: math.caretIsXOR, quoteAlgebraSymbols: exact.isPolynomial)
        guard let source else { return nil }
        let interpretation = ResultClipboard.Payload.Interpretation(expression: source, degrees: math.degrees,
                                                                     caretIsXOR: math.caretIsXOR, searchRange: exact.searchRange)
        let radix: Int? = if shownForm == .base, case .base(let base) = resolution?.requested?.parameter { base }
            else { nil }
        return .init(v: 1, value: snapshot, conditions: exact.conditions, fidelity: exact.isEstimate ? .estimate : exact.retainedFidelity,
                     interpretation: interpretation, form: shownForm.id,
                     automaticRule: resolution.map(\.selectedBy).flatMap { rule in
                         DefaultSelection(form: shownForm, rule: rule).formatRequest == nil ? nil : rule
                     }, precision: displayedPrecision, radix: radix,
                     machineWord: shownForm == .binaryWidth ? exact.machineWord : nil,
                     mixedUnits: shownForm == .mixedUnits ? exact.mixedUnits : nil)
    }

    var canCopyResult: Bool { !isUnfinished && !answerStale && input == presentedInput && !answer.isEmpty }
    var canCopy: Bool { plot == nil && canCopyResult }

    /// A repeating decimal copies as 0.(476190); the overline mark has no plain-text form.
    var copyText: String? {
        guard canCopy else { return nil }
        return resolution?.copyText(style: exactCopy)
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
