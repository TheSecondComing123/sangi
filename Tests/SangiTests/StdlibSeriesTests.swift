import CQalc
import Testing
@testable import Sangi

@Test func taylorRemainderHasCorrectOrderAndCenter() async throws {
    let resolver = Resolver()
    for (source, copy) in [
        ("taylor(exp(x), x, 0, 3)", "1 + x + x^2/2 + x^3/6 + O(x^4)"),
        ("series(x^2,x,1,4)", "1 + 2*(x - 1) + (x - 1)^2 + O((x - 1)^5)"),
        ("maclaurin(sin(x),x,5)", "x - x^3/6 + x^5/120 + O(x^6)"),
        ("taylor(3,x,2,0)", "3 + O(x - 2)"),
        ("taylor(x^10,x,0,3)", "O(x^4)"),
        ("taylor(1/(1-x),x,0,3)", "1 + x + x^2 + x^3 + O(x^4)"),
        ("taylor(ln(1+x),x,0,3)", "x - x^2/2 + x^3/3 + O(x^4)"),
        ("taylor(sqrt(x),x,4,2)", "2 + (x - 4)/4 - (x - 4)^2/64 + O((x - 4)^3)"),
        ("taylor(exp(x^2),x,0,5)", "1 + x^2 + x^4/2 + O(x^6)"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .series && result.rowForms == [.series, .latex], Comment(rawValue: source))
        #expect(result.view?.copyText == copy, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact && result.view?.displayFidelity == .exact)
    }
    let last = await resolver.evaluate(EvaluationInput("taylor(x^32,x,0,32)"))
    #expect(last.view?.copyText == "x^32 + O(x^33)")
    let latex = await resolver.view(FormRequest(.latex), of: last)
    #expect(latex.view?.copyText == #"x^{32} + \mathrm{O}\left(x^{33}\right)"#)
    let series = await resolver.view(FormRequest(.series), of: latex)
    #expect(series.value === last.value && series.view?.copyText == last.view?.copyText)

    for source in ["taylor(1/x,x,0,3)", "taylor((x-1)/(x-1),x,1,3)",
                   "taylor(x^4*(1/x),x,0,0)", "taylor(sqrt(x),x,0,3)", "taylor(ln(x),x,0,3)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view == nil && result.status.validity == .invalidInput, Comment(rawValue: source))
    }
    #expect(await resolver.evaluate(EvaluationInput("taylor(exp(x),x,0,33)")).status.info?.code == "size-limit")
    #expect(await resolver.evaluate(EvaluationInput("taylor(exp(x),x,1,3)")).status.validity == .unsupported)
    #expect(await resolver.evaluate(EvaluationInput("1+taylor(exp(x),x,0,3)")).status.validity == .unsupported)

    var degrees = MathOptions()
    degrees.degrees = true
    let bare = await resolver.evaluate(EvaluationInput("taylor(sin(x),x,0,3)", math: degrees))
    #expect(bare.status.validity == .unsupported && bare.view == nil)
    let explicit = await resolver.evaluate(EvaluationInput("taylor(sin(2*x*rad),x,0,3)", math: degrees))
    #expect(explicit.view?.copyText == "2*x - 4*x^3/3 + O(x^4)")
}

@Test func closedSumKeepsIntegerBoundAndEmptyCase() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for source in ["sum(k^2,k,1,n)", "sum(k^2,1,n,k)", "sum(k^2,k=1..n)", "Σ k², k=1..n"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .factored && result.rowForms == [.factored, .expanded, .latex])
        let copy = try #require(result.view?.copyText)
        #expect(copy == "n*(n + 1)*(2*n + 1)/6 if n >= 1; 0 if n < 1  (n ∈ ℤ)")
        guard case .conditional(let branches)? = result.metadata.coverage else {
            Issue.record("Missing closed sum branches")
            continue
        }
        #expect(branches.map { $0.conditions.first?.predicate.kind } == [.integerAtLeast, .integerBelow])
        #expect(branches.last?.text == "0" && branches.last?.conditions.first?.predicate.value == "1")
        let expanded = await resolver.view(FormRequest(.expanded), of: result)
        #expect(expanded.value === result.value)
        #expect(expanded.view?.copyText == "(1/3)*n^3 + (1/2)*n^2 + (1/6)*n if n >= 1; 0 if n < 1  (n ∈ ℤ)")
        #expect(await resolver.evaluate(EvaluationInput(copy)).status.validity == .invalidInput)
    }

    let shifted = await resolver.evaluate(EvaluationInput("sum((2*k^3-k)/5,k=-2..n)"))
    guard case .closedSum(_, _, let formula)? = shifted.view?.tree else {
        Issue.record("Missing closed sum formula")
        return
    }
    let polynomial = try #require(formula.exactCopy(.plain))
    for n in -2...5 {
        let total = (-2...n).reduce(0) { $0 + 2 * $1 * $1 * $1 - $1 }
        let expected = await resolver.evaluate(EvaluationInput("\(total)/5"))
        let exact = await resolver.evaluate(EvaluationInput("replace(\(polynomial),n,\(n))"))
        #expect(exact.view?.copyText == expected.view?.copyText)
    }
    #expect(shifted.slot == "n ∈ ℤ, n ≥ −2  ·  0 for n < −2")
    #expect(await resolver.evaluate(EvaluationInput("replace(sum(k^2,k=1..n),n,0)")).view?.text == "0")
    #expect(await resolver.evaluate(EvaluationInput("replace(sum(k^2,k=1..n),n,1/2)")).status.validity == .invalidInput)

    for source in ["sum((k-1)^0,k=1..n)", "sum((k-1)/(k-1),k=1..n)", "sum(sin(k),k=1..n)"] {
        #expect(await resolver.evaluate(EvaluationInput(source)).status.validity == .unsupported)
    }
    let saved = try #require(shifted.value)
    for (upper, expected) in [("-3", "0"), ("-2", "−14 ∕ 5"), ("1", "−14 ∕ 5")] {
        let result = await engine.evaluate("replace(ans,n,\(upper))", bindings: ["ans": saved])
        #expect(result.text == expected, Comment(rawValue: upper))
    }
    let fractional = await engine.evaluate("replace(ans,n,1/2)", bindings: ["ans": saved])
    #expect(fractional.nativeStatus == QALC_STATUS_ERROR && fractional.text.isEmpty)
    let guarded = await engine.evaluate("x/x", captureValue: true, canonical: true)
    let restricted = try #require(guarded.value)
    #expect(!guarded.conditions.isEmpty)
    for source in ["replace(ans,n,m)", "sum(k^2,k=m..n)", "taylor(x,x,m,1)", "taylor(x,x,0,m)"] {
        let result = await engine.evaluate(source, bindings: ["ans": saved, "m": restricted], canonical: true)
        #expect(result.nativeStatus == QALC_STATUS_UNSUPPORTED && result.text.isEmpty, Comment(rawValue: source))
    }

    let snapshot = ResultClipboard.Payload(
        v: 1, value: "calculus-expansion n -1 2 q -1 0 1 1 q -1 0 0 1 q -1 0 2 1 n q -1 0 0 1",
        conditions: [], fidelity: .exact, interpretation: .init(expression: "0", degrees: false, caretIsXOR: false),
        form: .factored
    )
    #expect(await engine.restore(snapshot) == nil)
    let multiLetter = await resolver.evaluate(EvaluationInput("sum(k^2,k=1..terms_1)"))
    #expect(multiLetter.view?.copyText == "terms_1*(terms_1 + 1)*(2*terms_1 + 1)/6 if terms_1 >= 1; 0 if terms_1 < 1  (terms_1 ∈ ℤ)")
    let linear = await resolver.evaluate(EvaluationInput("sum(2,k=1..n)"))
    #expect(linear.rowForms == [.factored, .latex])
    let explicit = await resolver.view(FormRequest(.expanded), of: linear)
    #expect(explicit.selected == .expanded && explicit.rowForms == [.factored, .expanded, .latex])
}

@Test func seriesAndClosedSumReleaseCalculatorLaneAndStop() async throws {
    let engine = Engine()
    for (source, expire) in [("taylor(exp(x),x,0,32)", false), ("sum(k^16,k=1..n)", true)] {
        let hold = FlintHold(1)
        defer { hold.release() }
        let task = Task { await engine.evaluate(source, captureValue: true, canonical: true, hold: hold) }
        try #require(await hold.reached())
        #expect(await engine.evaluate("2+3").text == "5")
        if expire { hold.expire() } else { task.cancel() }
        let halted = await task.value
        if expire { #expect(halted.nativeStatus == QALC_STATUS_TIMEOUT) }
        #expect(halted.stopped && halted.value == nil && halted.text.isEmpty)
        hold.release()
        try #require(await hold.reached(finished: true))
    }
}
