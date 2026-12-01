import Testing
@testable import Sangi

private let alan = "x/(x^2+5x+6)-2/(x^2+4x+4)"

@Test func rationalExpressionForms() async {
    let engine = Engine()
    let combined = await engine.evaluate(alan)
    #expect(combined.text == "(x² − 6) ∕ ((x + 2)² (x + 3))")
    #expect(combined.polynomialForm == .combined)
    #expect(combined.polynomialForms == [.combined, .factored, .expanded, .partialFractions])
    #expect(combined.note == "x ≠ −2, x ≠ −3")
    if case .divide = combined.tree {} else { Issue.record("Expected one structured fraction") }
    #expect(await engine.evaluate(alan, form: .expanded).text == "(x² − 6) ∕ (x³ + 7x² + 16x + 12)")
    #expect(await engine.evaluate(alan, form: .partialFractions).text == "3 ∕ (x + 3) − 2 ∕ (x + 2)² − 2 ∕ (x + 2)")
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
    ("zeros(x^2+1)", "No real zeros"),
    ("zeros(x^2-6)", "x = −√(6), √(6)"),
    ("zeros((x-1)^2/(x-1))", "No real zeros"),
    ("zeros((x^2-1)/(x-1))", "x = −1"),
    ("zeros(0/(x-1))", "Every point in the domain is a zero"),
])
func exactPolynomialOperations(_ input: String, _ expected: String) async {
    let result = await Engine().evaluate(input)
    #expect(!result.isError && result.text == expected)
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
