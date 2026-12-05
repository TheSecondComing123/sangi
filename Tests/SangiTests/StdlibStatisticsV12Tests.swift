import Testing
@testable import Sangi

@Test func statisticsRespectDimensionsAndAffineTemperature() async {
    let resolver = Resolver()
    for source in ["stdev([1 m,2 s])", "mean([0 m,2 s])", "var([0 m,2 s])",
                   "mean([30 °C,20 Δ°C])", "stdev([30 °C,20 Δ°C])", "var([30 °C,20 Δ°C])",
                   "weightedmean([30 °C,20 Δ°C],[1,1])", "cov([1 °C,2 Δ°C],[3 °C,4 °C])",
                   "mean([[30 °C,20 °C],[20 Δ°C,20 Δ°C]])", "var([[30 °C,20 °C],[20 Δ°C,20 Δ°C]])"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
    for (source, expected) in [("mean([1 m,200 cm])", "1.5 m"), ("mean([0,2 m])", "1 m"),
                               ("mean([20 °C,68 °F]) to °F", "68°F"),
                               ("stdev([20 °C,68 °F]) to Δ°F", "0 Δ°F"),
                               ("var([30 °C,68 °F])", "50 Δ°C^2")] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == expected, Comment(rawValue: source))
    }
    let conversion = await resolver.evaluate(EvaluationInput("stdev([30 °C,68 °F]) to °F"))
    #expect(conversion.status.info?.code == "delta-target")
}

@Test func pairedStatisticsValidateShapeAndDivisor() async throws {
    let resolver = Resolver()
    for (source, answer) in [
        ("cov([1,2,3],[3,2,1])", "−1"),
        ("pcov([1,2,3],[3,2,1])", "−2 ∕ 3"),
        ("pcov([1],[2])", "0"),
        ("corr([1,2,3],[2,3,5])", "≈ 0.981981"),
        ("corr([10^80+1,10^80+2,10^80+3],[10^80+3,10^80+2,10^80+1])", "−1"),
        ("correl([1 m,200 cm,3 m],[6 s,4 s,2 s])", "−1"),
        ("2+pearson([1;2;3],[2,4,6])", "3"),
        ("cor([1,2],[2,3])", "1"),
        ("corr([−1,0,1],[1,0,1])", "0"),
        ("weightedmean([10,20],[1,3])", "35 ∕ 2"),
        ("1+weightedmean([10,20],[0,2])", "21"),
        ("weightedmean([1 m,300 cm],[1,1])", "2 m"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .valid && result.view?.text == answer, Comment(rawValue: source))
    }

    let correlation = await resolver.evaluate(EvaluationInput("corr([1,2,3],[2,3,5])"))
    #expect(correlation.metadata.retainedFidelity == .exact && correlation.view?.copyText == "≈ 0.981981")
    let recovered = await Engine().evaluate("ans^2", bindings: ["ans": try #require(correlation.value)])
    #expect(recovered.text == "27 ∕ 28" && !recovered.approximate)

    for source in ["corr([1,1],[1,2])", "corr([1,2],[1,1])", "corr([pi,pi],[1,2])", "corr([sin(1),sin(1)],[1,2])"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .undefined && result.view == nil, Comment(rawValue: source))
    }
    for source in [
        "corr([1],[2])", "corr([1,2],[2,4,6])", "corr(1,2)", "corr([],[])",
        "corr([1,[2,3]],[1,2,3])", "corr([1,sort([2,3])],[1,2,3])",
        "corr([1,inf],[1,2])", "corr([1,i],[1,2])",
        "corr([1,1],[1 m,2 s])", "corr([1,2],[interval(1,2),3])",
        "weightedmean([1,2],[0,0])", "weightedmean([1,2],[-1,2])",
        "weightedmean([1,2],[1 s,2 s])", "weightedmean([1],[1,2])",
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
    for source in ["corr(1:4097,1:4097)", "weightedmean(1:4097,1:4097)", "corr([2^8192,1],[2,3])"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.info?.code == "size-limit" && result.view == nil, Comment(rawValue: source))
    }
    let nested = await resolver.evaluate(EvaluationInput("1+corr([1,sqrt(2),3],[1,2,3])"))
    #expect(nested.view?.copyText?.hasPrefix("≈ ") == true)
}

@Test @MainActor func regressionRejectsConstantPredictorAndPreservesSlope() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let source = "linreg([1,2,3],[2,4,6])"
    let fit = await resolver.evaluate(EvaluationInput(source))
    #expect(fit.metadata.kind == .lineFit && fit.metadata.retainedFidelity == .exact)
    #expect(fit.rowForms == [.equation, .coefficients, .latex])
    #expect(fit.view?.text == "ŷ = 2x")
    #expect(fit.view?.copyText == "ŷ = 2*x")
    guard case .lineFit(let slope, let intercept, let equation, let approximate)? = fit.view?.tree else {
        Issue.record("Regression did not produce a typed figure")
        return
    }
    #expect(slope == .number("2") && intercept == .number("0") && equation != nil && !approximate)
    #expect((await resolver.view(FormRequest(.latex), of: fit)).view?.text == #"\hat{y} = 2x"#)
    let coefficients = await resolver.view(FormRequest(.coefficients), of: fit)
    #expect(coefficients.view?.copyText == "slope = 2, intercept = 0")

    let snapshot = try #require(fit.value?.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .exact,
                                          interpretation: .init(expression: source, degrees: false, caretIsXOR: false),
                                          form: .coefficients)
    let restored = try #require(await engine.restore(payload))
    let restoredAnswer = await engine.format(FormRequest(.coefficients), value: restored, math: MathOptions())
    #expect(restoredAnswer.kind == .lineFit && restoredAnswer.text == "slope = 2, intercept = 0")
    let referenced = await engine.evaluate("ans", bindings: ["ans": restored], captureValue: true, canonical: true)
    #expect(referenced.kind == .lineFit && referenced.text == "ŷ = 2x")
    #expect((await engine.evaluate("1+ans", bindings: ["ans": restored])).text.isEmpty)

    for (source, expected) in [
        ("linreg([1,2],[3,1])", "slope = -2, intercept = 5"),
        ("linreg([1/2,3/2,5/2],[0,2,4])", "slope = 2, intercept = -1"),
        ("linreg([1,2,3],[4,4,4])", "slope = 0, intercept = 4"),
        ("linreg([10^80+1,10^80+2],[2*10^80+3,2*10^80+5])", "slope = 2, intercept = 1"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source, request: FormRequest(.coefficients)))
        #expect(result.view?.copyText == expected, Comment(rawValue: source))
    }
    let inexact = await resolver.evaluate(EvaluationInput("linreg([sqrt(2),2],[3,1])"))
    #expect(inexact.metadata.retainedFidelity == .rounded && inexact.view?.text == "ŷ ≈ −3.41421x + 7.82843")
    #expect(inexact.selected == .equation && inexact.rowForms == fit.rowForms)
    let horizontal = await resolver.evaluate(EvaluationInput("linreg([1,2],[pi,pi])"))
    #expect(horizontal.view?.text == "ŷ ≈ 3.14159")
    let spoken = await engine.evaluate("linreg([sqrt(2),2],[3,1])", canonical: true).spoken
    #expect(spoken.hasPrefix("y hat approximately equals "))
    for source in ["linreg([1,1],[0,2])", "linreg([sin(1),sin(1)],[1,2])"] {
        let constantX = await resolver.evaluate(EvaluationInput(source))
        #expect(constantX.status.validity == .undefined && constantX.view == nil, Comment(rawValue: source))
    }
    for source in ["linreg([1],[2])", "linreg([1,2],[3,4,5])", "linreg([1,2],[3,inf])",
                   "linreg([1,1],[2 m,3 m])", "linreg([1,2],[interval(1,2),3])"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
}

@Test func distanceRequiresCompatibleCoordinateDimensions() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("distance([0,0],[3,4])", "5"),
        ("distance([0 m,0 m],[3 m,4 m])", "5 m"),
        ("dist([0 m,0 m],[300 cm,400 cm])", "5 m"),
        ("distance([0,0],[3 m,4 m])", "5 m"),
        ("distance([3 m,4 m],[3 m,4 m])", "0 m"),
        ("distance([0 m/s,0 m/s],[3 m/s,4 m/s])", "5 m ∕ s"),
        ("distance([2],[5])", "3"),
        ("1+dist([0;0],[3,4])", "6"),
        ("hypot(3,4)", "5"),
        ("hypot(-3,4)", "5"),
        ("hypot(0,0)", "0"),
        ("hypot(0 m,4 km)", "4 km"),
        ("hypot(3,4) as hex", "0x5"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .valid && result.view?.text == expected, Comment(rawValue: source))
    }
    for source in [
        "distance([0 m,0 s],[1 m,1 s])", "distance([0 m,0 m],[0 m,0 s])",
        "distance([0,1],[4 m,5 m])", "distance([0,0],[1,2,3])", "distance([],[])",
        "distance([0,sort([0,0])],[3,4,5])", "distance([0,0],[inf,0])", "distance(0,3)",
        "hypot(0 s,4 m)", "hypot(0,inf)", "hypot(i,2)", "hypot([3,4],2)",
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
    let radical = await resolver.evaluate(EvaluationInput("hypot(1,1)"))
    #expect(radical.rowForms == [.exact, .decimal, .latex] && radical.view?.copyText == "sqrt(2)")
    let decimal = await resolver.view(FormRequest(.decimal), of: radical)
    #expect(decimal.view?.displayFidelity == .rounded && decimal.view?.copyText?.hasPrefix("≈ 1.414") == true)
    let trig = await resolver.evaluate(EvaluationInput("hypot(sqrt(2) m,sin(1) m)"))
    #expect(trig.status.validity == .valid && trig.view?.copyText?.hasPrefix("≈ 1.6456") == true)
}
