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

@Test func varianceAndCovarianceUseDeclaredDivisors() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("var([1,2,3])", "1"), ("variance(1,2,3)", "1"),
        ("pvar([1,2,3])", "2 ∕ 3"), ("varp([1,2,3])", "2 ∕ 3"),
        ("stdev(1,2,6) as exact", "√(7)"), ("stdevp([1,2,3]) as exact", "√(6) ∕ 3"),
        ("pvar([1])", "0"), ("pstdev(1)", "0"), ("pcov([1],[2])", "0"),
        ("cov([2,2],[9,3])", "0"), ("pcov([1,2],[2,4])", "1 ∕ 2"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == expected, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact)
    }
    for (source, message) in [
        ("var([1])", "var needs at least 2 values"), ("1+var([1])", "var needs at least 2 values"),
        ("stdev([1])", "stdev needs at least 2 values"), ("mean([])", "mean needs at least 1 value"),
        ("median([])", "median needs at least 1 value"), ("var([1,inf])", "var needs finite values"),
        ("cov([1],[2])", "cov needs at least 2 values"),
        ("pcov([1,2],[5,6,7])", "pcov needs lists of the same length"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
        #expect(result.status.info?.message == message)
    }
}

@Test func covarianceUsesSettledSampleDivisor() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("cov([1,2,3],[3,2,1])", "−1"), ("covar([1,2,3],[3,2,1])", "−1"),
        ("pcov([1,2,3],[3,2,1])", "−2 ∕ 3"), ("2+cov([1,2,3],[3,2,1])", "1"),
        ("cov(1:3,5:7)", "1"), ("cov([1;2;3],[1,2,3])", "1"),
        ("cov([[1],[2],[3]],[1,2,3])", "1"), ("cov([1 2 3],[1,2,3])", "1"),
        ("cov([10^50+1,10^50+3],[10^50+2,10^50+6])", "4"),
        ("cov([1/2,3/2],[4/3,1/3])", "−1 ∕ 2"), ("cov([1 m,2 m],[3 s,7 s])", "2 m⋅s"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == expected, Comment(rawValue: source))
    }
    for source in ["cov(1,2)", "cov([1,2],[i,2])", "pcov([1,2;3,4],[1,2])",
                   "cov([1,2],[2,inf])", "cov([1,[2,3]],[1,2,3])"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
    for source in ["cov([1,2],[3,1±1])", "cov([1,2],[3,uncertainty(1,1)])"] {
        let uncertain = await resolver.evaluate(EvaluationInput(source))
        #expect(uncertain.status.validity == .valid && uncertain.metadata.retainedFidelity != .exact)
    }
}

@Test func percentileDefaultTypeSevenAndExplicitMethodOne() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("percentile([1,2,3,4],25)", "7 ∕ 4"), ("percentile([1,2,3,4],25,1)", "1"),
        ("percentile([1,2,3,4],50,1)", "2"), ("percentile([1,2,3],50,4)", "3 ∕ 2"),
        ("percentile([10,2,1,1],75)", "4"), ("percentile([4,2,1,3],0)", "1"),
        ("percentile([4,2,1,3],100)", "4"), ("percentile([5],40)", "5"),
        ("quantile([1,2,3,4],0.25)", "7 ∕ 4"), ("quantile(1:4,1/4)", "7 ∕ 4"),
        ("quantile([4,2,1,3],1)", "4"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == expected, Comment(rawValue: source))
    }
    for source in ["percentile([],25)", "percentile([1,2],-1)", "percentile([1,2],101)",
                   "percentile([1,2],[25,50])", "percentile([1,2],25,2.5)",
                   "percentile([1,2],25,10)", "quantile([1,2],25)", "quantile([1,2],-1)",
                   "quantile([1,2;3,4],1/4)", "quantile([1,inf],0)", "quantile([1,[2,3]],1/4)",
                   "quantile(([1,[2,3]]),1/4)", "quantile([1,([2,3])],1/4)",
                   "quantile([vector(1,2),3,4],1/4)", "quantile([1,sort([2,3])],1/4)",
                   "quantile([1,2,3,4],interval(.2,.3))",
                   "quantile([1,2],1/4,1)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
}

@Test func shortExactMeasurementOverridesDecimalDefault() async throws {
    let resolver = Resolver()
    for (source, answer, row) in [
        ("mean([1,2,6])", "3", [FormID.exact, .latex]),
        ("median([1,2,9,10])", "11 ∕ 2", [FormID.exact, .decimal, .latex]),
        ("mean([998/999,998/999])", "998 ∕ 999", [FormID.exact, .decimal, .latex]),
        ("pvar([1,2,3])", "2 ∕ 3", [FormID.exact, .decimal, .latex]),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .exact && result.selectedBy == .canonical && result.rowForms == row)
        #expect(result.view?.text == answer && result.view?.displayFidelity == .exact)
    }
    let measured = await resolver.evaluate(EvaluationInput("stdev([1,2,6])"))
    #expect(measured.selected == .decimal && measured.selectedBy == .measurement)
    #expect(measured.rowForms == [.exact, .decimal, .latex])
    #expect(measured.view?.copyText == "2.64575" && measured.metadata.retainedFidelity == .exact)
    let exact = await resolver.view(FormRequest(.exact), of: measured)
    #expect(exact.view?.text == "√(7)" && exact.view?.copyText == "sqrt(7)")
    #expect(exact.view?.displayFidelity == .exact)
    let recovered = await Engine().evaluate("ans^2", bindings: ["ans": try #require(measured.value)])
    #expect(recovered.text == "7")
    #expect((await resolver.evaluate(EvaluationInput("cov([1,2,3],[3,2,1])"))).completionForms.contains(.hex))
    #expect(!(await resolver.evaluate(EvaluationInput("pcov([1,2,3],[3,2,1])"))).completionForms.contains(.hex))
    #expect((await resolver.evaluate(EvaluationInput("median([5,6])"))).completionForms.contains(.mixed))
}

@Test func statisticsEnforceDatasetAdmissionBeforeCalculation() async {
    let resolver = Resolver()
    let list = "[" + Array(repeating: "1", count: 4097).joined(separator: ",") + "]"
    for source in ["mean(\(list))", "var(1:4097)", "cov(1:4096,1:4097)", "quantile(1:4097,1/2)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.info?.code == "size-limit" && result.view == nil, Comment(rawValue: source))
    }
    let admitted = await resolver.evaluate(EvaluationInput("quantile(1:4096,1/2)"))
    #expect(admitted.view?.copyText == "2048.5")
    let exact = await resolver.view(FormRequest(.exact), of: admitted)
    #expect(exact.view?.copyText == "4097/2")
}
