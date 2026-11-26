import Foundation
import Testing
@testable import Sangi

@Test(arguments: LibraryEntry.entries)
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
    let speeds = await Completion.target(source: "5 km/h", prefix: "").targets(using: engine)
    #expect(speeds.map(\.insertion) == ["m/s", "mph", "kn", "ft/s"])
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
    #expect(LibraryEntry.byName["nextprime"]?.description == "smallest prime ≥ n")
    #expect(await engine.evaluate("nextprime(13)").text == "13")
    #expect(await engine.evaluate("nextprime(14)").text == "17")
    #expect(Completion.word("atan").words(in: "atan", recent: []).map(\.insertion) == ["atan(x)", "atan2(y, x)"])
}

@Test func kilowattHourIsAnEnergyTarget() async {
    let engine = Engine()
    let ordinary = await engine.evaluate("1000 J to kWh")
    let preview = await engine.evaluate("1000 J to kWh", unitPreview: true)
    #expect(!ordinary.isError && !ordinary.text.isEmpty)
    #expect(!preview.isError && preview.text == ordinary.text)
    let targets = await Completion.target(source: "1000 J", prefix: "").targets(using: engine)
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
