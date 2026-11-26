import Foundation
import Testing
@testable import Sangi

@Test(arguments: ["x=5", "θ = 2", "x_1 = 3", " x = 255 to hex ", "x = "])
func assignmentRecognizesOriginalSpelling(_ input: String) {
    #expect(Reading.assignment(in: input) != nil)
}

@Test(arguments: ["solve x = 2y", "x == 5", "5 = x", "f(x) = x^2", "x^2 = 4", "x² = 4"])
func equationsAreNotAssignments(_ input: String) {
    #expect(Reading.assignment(in: input) == nil)
}

@Test @MainActor func scopeKeepsExactValuesAndRefreshesDependents() async {
    let model = barWithTestEditor()
    model.keepRecent = false
    func submit(_ input: String) async {
        model.input = input
        await model.waitForEvaluation()
        model.submit()
        #expect(model.input.isEmpty)
    }
    await submit("r = 5")
    await submit("area = π*r^2")
    model.input = "area/2"
    await model.waitForEvaluation()
    #expect(model.answer == "(25 ∕ 2) ⋅ π")
    #expect(model.variables.map(\.name) == ["r", "area"])
    await submit("r=r+1")
    #expect(model.variables.map(\.answer.text) == ["6", "36π"])
    model.input = "r = area"
    await model.waitForEvaluation()
    #expect(model.status?.isError == true)
    #expect(model.variables.map(\.answer.text) == ["6", "36π"])

    await submit("x = 1/3 to decimal")
    model.input = "3x"
    await model.waitForEvaluation()
    #expect(model.answer == "1")
    await submit("255 to hex")
    model.input = "ans + 1"
    await model.waitForEvaluation()
    #expect(model.answer == "256")
    model.evaluate()
    await model.waitForEvaluation()
    model.select(.hex)
    await model.waitForEvaluation()
    #expect(model.answer == "0x100")
    await submit("x = rand(1000)")
    model.input = "x-x"
    await model.waitForEvaluation()
    #expect(model.answer == "0")
    #expect(model.recent.isEmpty)
}

@Test @MainActor func scopeAliasesLeaveBuiltinsAndExamplesAlone() async throws {
    let model = barWithTestEditor()
    for input in ["m = 5", "h = 2", "cm = 10", "a = 3", "b = 4", "x = 5", "c = sqrt(a^2 + b^2)"] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.status?.isError != true)
        model.submit()
        #expect(model.input.isEmpty)
    }
    #expect(model.variables.last?.answer.text == "5")
    model.input = "5 km/h to m/s"
    await model.waitForEvaluation()
    #expect(model.answer == "(25 ∕ 18) m ∕ s")
    model.input = "5 m to cm"
    await model.waitForEvaluation()
    #expect(model.answer == "500 cm")
    model.input = "2m"
    await model.waitForEvaluation()
    #expect(model.answer == "10")
    let engine = Engine()
    #expect(!(await engine.evaluate("5 m to ft")).isError)
    #expect(await engine.evaluate("solve x^2 = 4").text == "x = 2 || x = −2")
    #expect(await engine.evaluate("integrate(x^2, 0, 1)").text == "1 ∕ 3")
    model.input = "solv"
    model.inputSelection = nil
    let example = try #require(model.exampleExpression)
    await model.loadExample(example)
    #expect(model.exampleAnswer?.text == "[2  −2]")
}

@Test @MainActor func scopeSubstitutesApproximateAndImplicitProducts() async {
    let model = barWithTestEditor()
    model.input = "x = sin(1)"
    await model.waitForEvaluation()
    model.submit()
    model.input = "ans + 1"
    await model.waitForEvaluation()
    #expect(model.approximate && model.answer.hasPrefix("1.84147"))
    model.input = "x(2+1)"
    await model.waitForEvaluation()
    #expect(model.approximate && model.answer.hasPrefix("2.52441"))
    model.input = "r = 3"
    await model.waitForEvaluation()
    model.submit()
    model.input = "2πr"
    await model.waitForEvaluation()
    #expect(model.answer == "6π")
    model.input = "r²"
    await model.waitForEvaluation()
    #expect(model.answer == "9")
}

@Test @MainActor func delayedDiagnosticKeepsLastAnswerAndCannotEditAnotherLine() async throws {
    let model = barWithTestEditor()
    model.input = "nCr(10,3)"
    await model.waitForEvaluation()
    model.input = "nCr(10,3) mod"
    #expect(model.diagnostic == nil)
    await model.waitForEvaluation()
    #expect(model.answer == "120")
    #expect(model.copyText == nil)
    let range = try #require(model.diagnostic?.range)
    #expect((model.input as NSString).substring(with: range) == "mod")
    #expect(model.applyFix())
    #expect(model.input == "nCr(10,3) mod 10^9 + 7")
    #expect(!model.applyFix())
    await model.waitForEvaluation()
    #expect(model.answer == "120")
    model.input = "2 mod"
    await model.waitForEvaluation()
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.answer == "2")
}

@Test @MainActor func editsRequireAnEditor() async {
    let model = BarModel()
    model.input = "fac"
    #expect(!model.acceptSuggestion())
    #expect(model.input == "fac")
    model.input = "r = 5"
    await model.waitForEvaluation()
    model.submit()
    #expect(model.input == "r = 5")
    #expect(model.recent.isEmpty && model.variables.isEmpty)
}

@Test func diagnosticRangesUseTheOriginalUTF16Text() async throws {
    let input = "5 ft IN kmh"
    let issue = try #require(await Engine().evaluate(input).diagnostic)
    #expect((input as NSString).substring(with: try #require(issue.range)) == "kmh")
    let unicode = "𝑥 + π × 2 − nCr(10,3) mod"
    let mod = try #require(InputDiagnostic.from("mod needs a modulus", in: unicode))
    #expect((unicode as NSString).substring(with: try #require(mod.range)) == "mod")
}

@Test @MainActor func ambiguousOperandsStayLinear() {
    #expect(InputSyntax("3/2x").nodes.contains { if case .text("/") = $0 { true } else { false } })
    #expect(InputSyntax("2^3!").nodes.contains { if case .text("^") = $0 { true } else { false } })
    #expect(InputSyntax("1/3").nodes.contains { if case .divide = $0 { true } else { false } })
    #expect(InputSyntax("2^3").nodes.contains { if case .power = $0 { true } else { false } })
}
