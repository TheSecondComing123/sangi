import CQalc
import Testing
@testable import Sangi

private let alan = "x/(x^2+5x+6)-2/(x^2+4x+4)"

@Test func rationalExpressionForms() async {
    let engine = Engine()
    let combined = await engine.evaluate(alan)
    #expect(combined.text == "(x² − 6) ∕ ((x + 2)² (x + 3))")
    #expect(combined.polynomialForm == .combined)
    #expect(Resolver.offers(for: combined, code: nil).row == [.combined, .partialFractions, .expanded, .latex])
    #expect(combined.note == nil && combined.conditions.count == 2)
    if case .divide = combined.tree {} else { Issue.record("Expected one structured fraction") }
    #expect(await engine.evaluate(alan, form: .expanded).text == "(x² − 6) ∕ (x³ + 7x² + 16x + 12)")
    #expect(await engine.evaluate(alan, form: .partialFractions).text == "3 ∕ (x + 3) − 2 ∕ (x + 2)² − 2 ∕ (x + 2)")
}

@Test func longDivisionRecomposesWithLowerDegreeRemainder() async throws {
    let engine = Engine()
    let numerator = "x^4+5x^3+6x^2", denominator = "x^2-1"
    let division = await engine.evaluate("(\(numerator))/(\(denominator))", form: .division)
    #expect(division.text == "x² + 5x + 7 + (5x + 7) ∕ (x² − 1)")
    let tree = try #require(division.tree)
    let source = try #require(tree.exactCopy(.plain))
    #expect(await engine.evaluate("together((\(source))*(\(denominator))-(\(numerator)))").text == "0")
    guard case .add(let terms) = tree, case .divide(let remainder, _)? = terms.last else {
        Issue.record("Expected a polynomial quotient plus a proper fraction")
        return
    }
    let remainderSource = try #require(remainder.exactCopy(.plain))
    #expect(await engine.evaluate("degree(\(remainderSource),x)").text == "1")
}

@Test func partialFractionsRecomposeWithRepeatedAndIrreduciblePoles() async throws {
    let engine = Engine()
    for denominator in ["(x+1)*(x+2)^2", "(x^2+1)^2*(x-1)"] {
        let answer = await engine.evaluate("apart(1/(\(denominator)))")
        let tree = try #require(answer.tree)
        guard case .add(let terms) = tree else { Issue.record("Expected several fractions"); continue }
        #expect(terms.count == 3)
        let source = try #require(tree.exactCopy(.plain))
        #expect(await engine.evaluate("together((\(source))*(\(denominator))-1)").text == "0")
    }
}

@Test(arguments: [
    ("factor(x^2-y^2)", "(x − y)(x + y)"),
    ("cancel((a^2-b^2)/(a-b))", "a + b"),
    ("cancel((t^2-1)/(t-1))", "t + 1"),
    ("expand((x+1)^3)", "x³ + 3x² + 3x + 1"),
    ("gcd(x/2+1/2,x^2+2x+1)", "x + 1"),
    ("lcm(x^2-1,x^2-2x+1)", "x³ − x² − x + 1"),
    ("quotient(x^3+2,x-1)", "x² + x + 1"),
    ("remainder(x^2+1,x-1)", "2"),
    ("divrem(x^2+1,x-1)", "[(x + 1)  2]"),
    ("partial fractions (x^5+1)/(x^2+1)^2", "x + (x + 1) ∕ (x² + 1)² − (2x) ∕ (x² + 1)"),
    ("zeros(x^2+1)", "No real solutions"),
    ("zeros(x^2-6)", "x = ±√6"),
    ("zeros((x-1)^2/(x-1))", "No real solutions"),
    ("zeros((x^2-1)/(x-1))", "x = −1"),
    ("zeros(0/(x-1))", "x ∈ ℝ ∖ {1}"),
])
func exactPolynomialOperations(_ input: String, _ expected: String) async {
    let result = await Engine().evaluate(input)
    let shown = Status.solveOutcome(result)?.message ?? result.text
    #expect(!result.isError && shown == expected)
}

@Test(arguments: [
    ("(x^2-1)/(x-1)", "x + 1", "x ≠ 1"),
    ("1/(1/x)", "x", "x ≠ 0"),
    ("x^(1+0)/x", "1", "x ≠ 0"),
    ("x^(-1/1)*x", "1", "x ≠ 0"),
    ("0/(x-1)", "0", "x ≠ 1"),
    ("(x-y)/(y-x)", "−1", "x−y ≠ 0"),
    ("cancel((t^2-1)/(t-1))", "t + 1", "t ≠ 1"),
])
func polynomialCancellationKeepsDomain(_ input: String, _ expected: String, _ domain: String) async {
    let result = await Engine().evaluate(input)
    #expect(!result.isError && result.text == expected && result.note == domain)
    #expect(result.visibleConditions.map(\.text) == [domain])
}

@Test func polynomialBindingKeepsDomain() async throws {
    let engine = Engine()
    let first = await engine.evaluate("cancel((t^2-1)/(t-1))", captureValue: true)
    let value = try #require(first.value)
    let reused = await engine.evaluate("together(r*(t-1))", bindings: ["r": value])
    #expect(reused.text == "t² − 1" && reused.note == "t ≠ 1")
    #expect(reused.polynomialForm == .combined)
}

@Test func algebraCopyQuotesAmbiguousSymbols() async throws {
    let engine = Engine()
    let answer = await engine.evaluate("cancel((t^2-1)/(t-1))")
    let copied = try #require(answer.tree?.exactCopy(.plain, quoteAlgebraSymbols: true))
    #expect(copied == "'t' + 1")
    #expect(await engine.evaluate(copied).text.contains("t"))
}

@Test(arguments: [
    ("together((x+y+z)^100000)", "Polynomial exceeds the exact algebra size limit"),
    ("cancel(foo)", "Use polynomials with rational coefficients"),
    ("0/(x-x)", "Division by zero"),
    ("quotient(x^2,0)", "Division by zero"),
    ("apart(1/(x+y))", "This form needs one variable"),
    ("gcd(1/x,x+1)", "This operation needs polynomial operands"),
    ("1+apart(1/(x+1))", "Use apart as a whole-line algebra command"),
])
func unsupportedPolynomialOperations(_ input: String, _ expected: String) async {
    let answer = await Engine().evaluate(input)
    #expect(answer.isError && answer.message == expected)
}

@Test func cancelledPoleSurvivesReducedScalarAndBinding() async throws {
    let engine = Engine()
    let original = await engine.evaluate("x/x", captureValue: true)
    let value = try #require(original.value)
    #expect(original.text == "1" && original.visibleConditions.map(\.text) == ["x ≠ 0"])
    let result = await engine.evaluate("ans+1", bindings: ["ans": value])
    #expect(result.text == "2" && result.visibleConditions.map(\.text) == ["x ≠ 0"])
}

@Test func violatedRetainedPredicateIsUndefined() async throws {
    let engine = Engine()
    let original = await engine.evaluate("(x^2-1)/(x-1)", captureValue: true)
    let value = try #require(original.value)
    for symbol in ["x", "'x'"] {
        let invalid = await engine.evaluate("replace(r,\(symbol),1)", bindings: ["r": value])
        #expect(invalid.nativeStatus == QALC_STATUS_UNDEFINED)
        let valid = await engine.evaluate("replace(r,\(symbol),2)", bindings: ["r": value])
        #expect(valid.text == "3" && valid.conditions.isEmpty)
    }
}

@Test func conditionalArithmeticCombinesAuthoredGuards() async throws {
    let engine = Engine()
    let original = await engine.evaluate("(x^2-1)/(x-1)", captureValue: true)
    let value = try #require(original.value)
    let combined = await engine.evaluate("r/(x+1)+x/x", bindings: ["r": value])
    #expect(combined.text == "2")
    #expect(combined.conditions.map(\.text) == ["x ≠ 1", "x ≠ −1", "x ≠ 0"])
}

@Test func displayedConditionsFollowSelectedDenominator() async {
    let resolver = Resolver()
    let result = await resolver.evaluate(EvaluationInput("((x^2-1)/(x-1))/(x-2)"))
    #expect(result.metadata.conditions.map(\.text) == ["x ≠ 1", "x ≠ 2"])
    #expect(result.view?.visibleConditions.map(\.text) == ["x ≠ 1"])
    for form in [FormID.factored, .expanded, .partialFractions, .longDivision, .latex] {
        let alternate = await resolver.view(FormRequest(form), of: result)
        #expect(alternate.selected == form)
        #expect(alternate.view?.visibleConditions.map(\.text) == ["x ≠ 1"])
        #expect(alternate.metadata.conditions == result.metadata.conditions)
    }
    let code = await resolver.view(FormRequest(.code), of: result)
    #expect(code.selected == .code)
    #expect(code.view?.copyText?.contains("≠") == false)
    let nested = await resolver.evaluate(EvaluationInput("1/sin(x)"))
    #expect(nested.view?.visibleConditions.isEmpty == true)
    #expect(nested.metadata.conditions.count == 1)
}

@Test func eliminatedLimitBinderDoesNotLeakDomain() async {
    let result = await Resolver().evaluate(EvaluationInput("limit(sin(x)/x,x,0)"))
    #expect(result.view?.text == "1")
    #expect(result.metadata.conditions.isEmpty)
}
