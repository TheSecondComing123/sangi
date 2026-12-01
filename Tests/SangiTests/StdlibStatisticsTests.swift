import Testing
@testable import Sangi

@Test func normalCDFRejectsInvalidSigma() async {
    let resolver = Resolver()
    for (source, name) in [("normcdf(1,0,-1)", "normcdf"), ("normcdf(1,0,0)", "normcdf"),
                           ("1+normcdf(1,0,1-1)", "normcdf"), ("normcdf(0,0,-1)", "normcdf"),
                           ("normsf(1,0,-1)", "normsf"), ("normsf(1,0,0)", "normsf")] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
        #expect(result.status.info?.message == "\(name) needs σ > 0")
    }
}

@Test func finiteNormalTailNeverClaimsExactEndpoint() async {
    let resolver = Resolver()
    for (source, preview, tail) in [
        ("normcdf(10,0,1)", "1", "upper"),
        ("normcdf(-10,0,1) to 3 dp", "0.000", "lower"),
        ("normsf(-10,0,1)", "1", "lower"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == "≈ " + preview && result.view?.copyText == "≈ " + preview, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .rounded && result.view?.displayFidelity == .rounded)
        #expect(result.slot == "\(tail) tail ≈ 7.62 × 10⁻²⁴" && result.status.info == nil)
    }
    for source in ["normcdf(0,0,1)", "normcdf(0,0,pi)"] {
        let exact = await resolver.evaluate(EvaluationInput(source))
        #expect(exact.view?.text == "1 ∕ 2" && exact.view?.displayFidelity == .exact && exact.slot == nil)
    }
    let uncertainScale = await resolver.evaluate(EvaluationInput("normcdf(10,0,interval(1,2))"))
    #expect(uncertainScale.slot == "upper tail ≤ 2.87 × 10⁻⁷")
    for (source, answer) in [("normcdf(inf,0,1)", "1"), ("normcdf(-inf,0,1)", "0"),
                              ("normsf(inf,0,1)", "0"), ("normsf(-inf,0,1)", "1")] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == answer && result.view?.displayFidelity == .exact && result.slot == nil,
                Comment(rawValue: source))
    }
}

@Test func normalCdfComplementIsDirectAndProper() async {
    let resolver = Resolver()
    for source in ["normsf(10,0,1)", "normsf(10)", "normsf(23,3,2)", "normcdf(-17,3,2)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == "≈ 7.61985 × 10⁻²⁴", Comment(rawValue: source))
        #expect(result.view?.displayFidelity == .rounded && result.slot == nil)
    }
    for source in ["normcdf(23,3,2)+normsf(23,3,2)", "normcdf(-2)+normsf(-2)"] {
        let sum = await resolver.evaluate(EvaluationInput(source))
        #expect(sum.view.flatMap { Double($0.text) } == 1 && sum.view?.displayFidelity == .rounded)
    }
}

@Test func normalCDFPreservesVectorArguments() async {
    let engine = Engine()
    let tuple = await engine.evaluate("normcdf([1,0,1])")
    let scalar = await engine.evaluate("normcdf(1,0,1)")
    #expect(tuple.text == scalar.text)
    let vector = await engine.evaluate("normcdf([1,2,3],0,1)")
    #expect(vector.text == "[0.84134475  0.97724987  0.99865010]")
}
