import Foundation
import CQalc
import SwiftUI
import Synchronization
import Testing
@testable import Sangi

@Test(arguments: LibraryEntry.entries + LibraryEntry.inverseOverloads)
func libraryExamplesEvaluate(_ entry: LibraryEntry) async {
    let answer = await Engine().evaluate(entry.example)
    #expect(!answer.isError && !answer.stopped && answer.tree != nil, "\(entry.example): \(answer)")
    #expect(!answer.text.isEmpty && answer.text != entry.example, "\(entry.example): \(answer)")
    #expect(!answer.text.lowercased().contains(entry.name.lowercased() + "("), "\(entry.example): \(answer)")
}

@Test func completionContextsAndRanking() {
    let recent = [
        RecentEntry("Fib(12)", Answer(text: "144")),
        RecentEntry("2 + 2", Answer(text: "4")),
        RecentEntry("factor(360)", Answer(text: "2³ ⋅ 3² ⋅ 5")),
    ]
    #expect(Completion.atEnd(of: "F")?.words(in: "F", recent: recent).map(\.insertion)
            == ["factor(n)", "factorial(n)", "fib(n)", "Fib(12)", "factor(360)"])
    #expect(Completion.atEnd(of: "2 + sq")?.words(in: "2 + sq", recent: recent).map(\.insertion) == ["sqrt(x)"])
    #expect(Completion.atEnd(of: "pi")?.words(in: "pi", recent: []).isEmpty == true)
    #expect(Completion.atEnd(of: "2.5 ") == .unit(""))
    #expect(Completion.atEnd(of: "5 k")?.unitMatches.map(\.symbol) == ["km", "kg", "kWh", "kHz", "kn", "km/h"])
    #expect(Completion.atEnd(of: "5 km/h IN ") == .target(source: "5 km/h", prefix: ""))
    #expect(Completion.atEnd(of: "5 km/h→") == .target(source: "5 km/h", prefix: ""))
    #expect(Completion.atEnd(of: "5 in") == nil)
    #expect(Completion.atEnd(of: "1e3") == nil)
    #expect(Completion.atEnd(of: "255 to hex") == .target(source: "255", prefix: "hex"))
}

@Test func dimensionalTargetsIncludeValues() async {
    let engine = Engine()
    let speed = await Resolver(engine: engine).evaluate(EvaluationInput("5 km/h"))
    let speeds = await Completion.target(source: "5 km/h", prefix: "m").targets(of: speed, using: engine).rows
    #expect(speeds.map(\.insertion) == ["m/s", "mph"])
    if case .unit(_, let answer)? = speeds.first {
        #expect(answer?.text == "(25 ∕ 18) m ∕ s")
    } else {
        Issue.record("Missing m/s conversion")
    }
    let wrong = await engine.evaluate("5 km/h to m", unitPreview: true)
    #expect(wrong.isError)
    #expect(!(await engine.evaluate("5 km/h to m")).isError)
    #expect((await engine.evaluate("5 to m", unitPreview: true)).isError)
    #expect((await engine.evaluate("5 m/m to m", unitPreview: true)).isError)
    #expect((await engine.evaluate("0 m to s", unitPreview: true)).isError)
    #expect((await engine.evaluate("5 kg to m/s", unitPreview: true)).isError)
    #expect((await engine.evaluate("0 m to cm", unitPreview: true)).text == "0 cm")
    #expect((await engine.evaluate("100 °C to °F", unitPreview: true)).text == "212 °F")
    let radical = await engine.evaluate("sqrt(8) m to cm", unitPreview: true)
    #expect(!radical.isError && radical.text.hasSuffix(" cm"))
}

@Test @MainActor func acceptingTemplateStartsAnEmptyCall() throws {
    let model = barWithTestEditor()
    model.input = "2 + fa"
    #expect(model.ghost == "ctor(")
    #expect(model.moveSuggestion(by: 1))
    #expect(model.ghost == "ctorial(")
    #expect(model.acceptSuggestion())
    #expect(model.input == "2 + factorial(")
    let selection = try #require(model.inputSelection)
    guard case .selection(let range) = selection.indices else {
        Issue.record("Expected a single selection")
        return
    }
    #expect(range.isEmpty && range.lowerBound == model.input.endIndex)
    #expect(model.argumentHint?.index == 0 && model.suggestions.isEmpty)
    model.escape { Issue.record("Esc should dismiss the argument hint first") }
    #expect(model.argumentHint == nil && model.input == "2 + factorial(")
    model.escape { Issue.record("Esc should clear the input next") }
    #expect(model.input.isEmpty)
}

@Test @MainActor func equivalentCaretUpdatesPreserveExplicitCompletion() async {
    let model = barWithTestEditor()
    model.keepRecent = false
    model.input = "interest = 0.05"
    await model.waitForEvaluation()
    model.submit()
    await model.waitForEvaluation()

    model.input = "i"
    let end = model.input.endIndex
    model.inputSelection = TextSelection(insertionPoint: end)
    for name in ["integral(f, a, b)", "isprime(n)", "im(z)", "interest"] {
        #expect(model.moveSuggestion(by: 1))
        #expect(model.highlightedSuggestion?.insertion == name)
    }
    // A missing binding and an explicit insertion point both mean the end.
    model.inputSelection = nil
    model.inputSelection = TextSelection(range: end..<end)
    #expect(model.highlightedSuggestion?.insertion == "interest")

    model.inputSelection = TextSelection(insertionPoint: model.input.startIndex)
    #expect(model.suggestions.isEmpty)
    model.inputSelection = TextSelection(insertionPoint: end)
    #expect(model.highlightedSuggestion?.insertion == "inv(a, m)")
}

@Test func argumentHintsTrackNestedCallsAndMatrices() {
    #expect(Completion.hint(in: "pow(2, gcd(3, 9), ")?.label == "m is the modulus")
    #expect(Completion.hint(in: "pow(2, gcd(3, ")?.argument == "b")
    #expect(Completion.hint(in: "inv([1, 2; 3, 4], ")?.index == 1)
    #expect(Completion.hint(in: #"gcd("a,b", "#)?.index == 1)
    #expect(Completion.hint(in: "gcd(12, 18)") == nil)
    #expect(Completion.hint(in: "ln(")?.note == nil)
}

@Test func libraryOverloadsKeepExistingCalls() async {
    let engine = Engine()
    #expect(await engine.evaluate("3 + inv(gcd(3, 6), 7)").text == "8")
    #expect(await engine.evaluate("2*pow(2, 10^18, 7)").text == "4")
    #expect(await engine.evaluate("pow(2, 10^18, 7").text == "2")
    #expect(await engine.evaluate("pow(2, 3)").text == "8")
    let inverse = await engine.evaluate("inv([1, 2; 3, 4])")
    #expect(!inverse.isError && !inverse.text.isEmpty)
    #expect(inverse.text == (await engine.evaluate("inverse([1, 2; 3, 4])")).text)
    #expect(await engine.evaluate("catalan(4)").text == "14")
    #expect(await engine.evaluate("normcdf(0, 0, 1)").text == "1 ∕ 2")
    let missingInverse = await engine.evaluate("1+inv(3, 6)")
    #expect(missingInverse.isError && missingInverse.message == "3 has no inverse mod 6")
    #expect(await engine.evaluate("phi 12").text == "4")
    #expect(await engine.evaluate("catalan 4").text == "14")
}

@Test func libraryPrimeAndAngleChoices() async {
    let engine = Engine()
    #expect(LibraryEntry.byName["nextprime"]?.description == "smallest prime > n")
    #expect(await engine.evaluate("nextprime(13)").text == "17")
    #expect(await engine.evaluate("nextprime(14)").text == "17")
    #expect(Completion.word("atan").words(in: "atan", recent: []).map(\.insertion) == ["atan(x)", "atan2(y, x)"])
}

@Test func kilowattHourIsAnEnergyTarget() async {
    let engine = Engine()
    let ordinary = await engine.evaluate("1000 J to kWh")
    let preview = await engine.evaluate("1000 J to kWh", unitPreview: true)
    #expect(!ordinary.isError && !ordinary.text.isEmpty)
    #expect(!preview.isError && preview.text == ordinary.text)
    let energy = await Resolver(engine: engine).evaluate(EvaluationInput("1000 J"))
    let targets = await Completion.target(source: "1000 J", prefix: "k").targets(of: energy, using: engine).rows
    #expect(targets.first?.insertion == "kWh")
}

@Test(arguments: [" to", " TO ", " in ", " as ", " into ", "→", " -> "])
@MainActor func awaitingConversionKeepsSourceAnswer(_ suffix: String) async throws {
    let model = BarModel()
    let source = "5 km/h"
    model.input = source
    await model.waitForEvaluation()
    try #require(model.copyText != nil)
    let answer = model.answer

    let input = source + suffix
    model.input = input
    await model.waitForEvaluation()
    #expect(model.isUnfinished && model.answer == answer && model.copyText == nil && model.status == nil)
    model.submit()
    #expect(model.input == input && model.recent.isEmpty)
}

@Test @MainActor func openCallUsesEngineArgumentValidation() async {
    let model = BarModel()
    model.input = "gcd(12"
    await model.waitForEvaluation()
    #expect(model.argumentHint != nil && !model.isUnfinished && model.status?.isError == true && model.answer.isEmpty)
    model.input = "gcd(12, "
    await model.waitForEvaluation()
    #expect(model.argumentHint != nil && !model.isUnfinished && model.status == nil && model.answer.isEmpty)
    model.input = "gcd(12, 18"
    await model.waitForEvaluation()
    #expect(model.argumentHint != nil && !model.isUnfinished && model.status == nil && model.answer == "6")
}

@Test(arguments: [("3 + 4 ", "7"), ("5 ", "5"), ("x^2 + x", "x² + x"), ("i", "i")])
@MainActor func returnKeepsAnAnswerRegardlessOfSuggestions(_ input: String, _ answer: String) async {
    let model = barWithTestEditor()
    model.input = input
    if input == "i" { await model.waitForEvaluation() }
    model.submit()
    await model.waitForEvaluation()
    #expect(model.input.isEmpty && model.recent.first?.input == input && model.recent.first?.text == answer)
}

@Test func pendingConversionDistinguishesInches() {
    #expect(Reading.pendingConversionSource(in: "5 in ") == nil)
    #expect(Reading.pendingConversionSource(in: "2 ft + 3 in") == nil)
    #expect(Reading.pendingConversionSource(in: "5 m^2 in") == "5 m^2")
    #expect(Reading.pendingConversionSource(in: "5 in to ") == "5 in")
}

@Test func connectorSuggestionsOrderFormsBeforeUnits() async {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let speed = await resolver.evaluate(EvaluationInput("5 km/h"))
    let rows = await Completion.target(source: "5 km/h", prefix: "").targets(of: speed, using: engine).rows
    let forms = rows.prefix { if case .form = $0 { true } else { false } }
    let units = rows.dropFirst(forms.count)
    #expect(!forms.isEmpty && !units.isEmpty && rows.count <= 5)
    #expect(forms.map(\.insertion).starts(with: speed.rowForms.compactMap { Words.byID[$0]?.canonical }))
    #expect(units.allSatisfy { if case .unit = $0 { true } else { false } })
    #expect(!units.contains { ["km", "kg", "h"].contains($0.insertion) })

    let integer = await resolver.evaluate(EvaluationInput("255"))
    let hex = await Completion.target(source: "255", prefix: "h").targets(of: integer, using: engine).rows
    #expect(hex.map(\.insertion) == ["hex"])
    #expect(hex.first?.preview?.text == "0xFF")
}

@Test @MainActor func aliasPrefixInsertsCanonicalName() async {
    let model = barWithTestEditor()
    model.input = "1/(x^2-1) as pf"
    await model.waitForTargetPreview()
    let flint = qalc_flint_started()
    model.input += "d"
    await model.waitForTargetPreview()
    #expect(model.highlightedSuggestion?.insertion == "partial fractions")
    #expect(model.highlightedSuggestion?.description == "computed when chosen")
    #expect(model.ghost.isEmpty)
    #expect(qalc_flint_started() == flint)
    #expect(model.acceptTabSuggestion())
    await model.waitForEvaluation()
    #expect(model.input == "1/(x^2-1) as partial fractions" && model.shownForm == .partialFractions)

    model.input = "x^2-1 as pri"
    await model.waitForTargetPreview()
    #expect(!model.suggestions.contains { $0.insertion == "factored" })
    model.input = "36 as pri"
    await model.waitForTargetPreview()
    #expect(model.highlightedSuggestion?.insertion == "factored" && model.ghost.isEmpty)
    model.input = "36 as p"
    await model.waitForTargetPreview()
    #expect(model.suggestions.map(\.insertion) == ["factored", "percent", "code"])
    #expect(!model.acceptTabSuggestion())
}

@Test func connectorPreviewUsesSettledValueWithoutHeavyWork() async {
    let calls = Mutex(0)
    let engine = Engine(observeNative: { _ in calls.withLock { $0 += 1 } })
    let resolver = Resolver(engine: engine)
    let source = "1/(x^2-1)"
    let retained = await resolver.evaluate(EvaluationInput(source))
    let count = calls.withLock { $0 }
    let flint = qalc_flint_started()
    let rows = await Completion.target(source: source, prefix: "partial f").targets(of: retained, using: engine).rows
    #expect(rows.map(\.insertion) == ["partial fractions"])
    #expect(rows.first?.description.contains("computed when chosen") == true)
    #expect(rows.first?.preview == nil)
    #expect(calls.withLock { $0 } == count && qalc_flint_started() == flint)
}

@Test(.timeLimit(.minutes(1))) @MainActor func targetPreviewNeverClobbersNewerInput() async throws {
    let model = BarModel()
    let ready = AsyncStream.makeStream(of: Void.self)
    var release: CheckedContinuation<Void, Never>?
    model.beforeTargetPreviewPublishes = { query in
        guard query == .target(source: "255", prefix: "h") else { return }
        await withCheckedContinuation {
            release = $0
            ready.continuation.yield(())
        }
    }
    model.input = "255 in h"
    let older = try #require(model.targetPreviewTask)
    for await _ in ready.stream { break }
    model.input = "16 in b"
    await model.waitForTargetPreview()
    #expect(model.highlightedSuggestion?.insertion == "binary")
    #expect(model.exampleAnswer?.text == "0b10000")
    release?.resume()
    await older.value
    #expect(model.input == "16 in b" && model.highlightedSuggestion?.insertion == "binary")
}

@Test @MainActor func rankAndInverseSuggestionsHaveCanonicalSignatures() {
    let inverses = Completion.word("inv").words(in: "inv", recent: [])
    #expect(inverses.map(\.insertion) == ["inv(matrix)", "inv(a, m)", "inv(matrix, m)"])
    #expect(Set(inverses.map(\.id)).count == 3)
    #expect(Completion.word("ran").words(in: "ran", recent: []).first?.insertion == "rank(matrix)")
    #expect(Completion.word("rk").words(in: "rk", recent: []).isEmpty)
    #expect(!Completion.word("N").words(in: "N", recent: []).contains { $0.insertion.hasPrefix("N(") })
    #expect(LibraryEntry.byName["factor"]?.description == "factor a number or polynomial")
    let model = barWithTestEditor()
    model.input = "inv"
    #expect(model.acceptSuggestion(model.suggestions.first))
    #expect(model.input == "inv(" && model.argumentHint?.argument == "matrix")
}

@Test @MainActor func completionKeysPreserveEditorSelection() async throws {
    let model = barWithTestEditor()
    let source = "255 in h"
    model.input = source
    await model.waitForTargetPreview()
    model.inputSelection = TextSelection(range: source.startIndex..<source.index(source.startIndex, offsetBy: 3))
    #expect(!model.acceptTabSuggestion())
    #expect(model.inputSelection?.indices == .selection(source.startIndex..<source.index(source.startIndex, offsetBy: 3)))
    model.inputSelection = TextSelection(insertionPoint: source.endIndex)
    await model.waitForTargetPreview()
    #expect(model.nextKeyboardFocus(from: .input, by: 1) == .suggestions)
    model.isComposing = true
    #expect(!model.acceptTabSuggestion() && model.suggestions.isEmpty)
    model.isComposing = false
    await model.waitForTargetPreview()
    model.submit()
    await model.waitForEvaluation()
    #expect(model.input == "255 in hex" && model.recent.isEmpty)
    #expect(model.inputSelection?.indices == .selection(model.input.endIndex..<model.input.endIndex))
    #expect(model.shownForm == .hex)
}

@Test @MainActor func connectorFormsReuseRetainedPrefixAndRankAboveUnits() async {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let model = BarModel(engine: Engine(observeNative: { operation in calls.withLock { $0.append(operation) } }))
    model.input = "5 km/h to "
    await model.waitForTargetPreview()
    #expect(model.suggestions.first?.insertion == "exact")
    #expect(model.suggestions.contains { if case .unit = $0 { true } else { false } })
    model.input = "5 km/h to la"
    await model.waitForTargetPreview()
    #expect(model.highlightedSuggestion?.insertion == "latex")
    #expect(calls.withLock { $0.filter { $0 == .evaluate }.count } == 1)
}

@Test @MainActor func helpExamplesResolveToAdvertisedViews() async {
    let model = BarModel()
    let resolver = Resolver()
    for (source, _) in HelpView.syntax {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.successful && result.view?.tree != nil, Comment(rawValue: source))
    }
    for source in HelpView.actions {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.successful && result.view?.tree != nil, Comment(rawValue: source))
    }
    for example in HelpView.forms {
        let result = await resolver.evaluate(EvaluationInput(example.source))
        #expect(example.matches(result), Comment(rawValue: example.source))
    }
    await model.loadHelpExamples()
    #expect(model.helpExamples.values.filter { $0.tree != nil }.count == 15)
}

@Test @MainActor func connectorDraftsRetainBaseAndCommittedUnitsStillWork() async {
    let model = barWithTestEditor()
    model.input = "5 in to"
    model.input += " "
    await model.waitForTargetPreview()
    #expect(model.suggestions.first?.insertion == "exact" && model.answer == "5 in")
    model.input = "5 J to k"
    await model.waitForTargetPreview()
    #expect(model.suggestions.map(\.insertion) == ["kWh"] && model.answer == "5 J" && model.status == nil)
    model.input = "5 km/h to m"
    await model.waitForTargetPreview()
    #expect(model.suggestions.map(\.insertion) == ["m/s", "mph"] && model.answer == "5 km ∕ h")
    model.submit()
    await model.waitForEvaluation()
    #expect(model.answer == "5000 m ∕ h" && model.suggestions.isEmpty)
    model.input = "100 °C to f"
    await model.waitForTargetPreview()
    await model.waitForEvaluation()
    #expect(model.answer == "212 °F" && model.suggestions.isEmpty)
    model.input = "0.375 as a "
    await model.waitForTargetPreview()
    #expect(model.answer == "0.375" && model.status == nil)
    #expect(model.suggestions.contains { $0.insertion == "fraction" })
    model.input = "255 as hex to b"
    await model.waitForTargetPreview()
    #expect(model.suggestions.isEmpty)
}
