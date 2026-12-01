import Synchronization
import Testing
@testable import Sangi

@Test func notationPriorityOnlyAppliesToScalars() async {
    let resolver = Resolver()
    let cases: [(String, FormID, SelectionRule)] = [
        ("(0.1+0.2)", .decimal, .notationDecimal),
        ("2.0+2", .decimal, .notationDecimal),
        ("0.5+1e0", .scientific, .notationScientific),
        ("1e-1+1/3", .fraction, .notationExact),
        ("0.1*sqrt(2)", .exact, .notationExact),
        ("0.1*pi", .exact, .notationExact),
        ("0.3*euler", .exact, .notationExact),
        ("2^100", .exact, .canonical),
        ("0.1+0.2=0.3", .exact, .canonical),
        ("x+0.5", .exact, .canonical),
    ]
    for (source, form, rule) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == form && result.selectedBy == rule, Comment(rawValue: source))
    }
    let explicit = await resolver.evaluate(EvaluationInput("0.375 as fraction"))
    #expect(explicit.selected == .fraction && explicit.selectedBy == .explicit && explicit.view?.copyText == "3/8")
    let integer = await resolver.evaluate(EvaluationInput("2.0 as fraction"))
    #expect(integer.selected == .exact && integer.selectedBy == .explicit && integer.view?.copyText == "2")
    let fallback = await resolver.evaluate(EvaluationInput("0.375", request: FormRequest(.hex)))
    #expect(fallback.selected == .decimal && fallback.selectedBy == .fallback && fallback.view?.copyText == "0.375")
}

@Test func shortRationalDefaultHasDefinedBoundary() async {
    let resolver = Resolver()
    let cases: [(String, FormID, SelectionRule, String)] = [
        ("mean([998/999,998/999])", .fraction, .canonical, "998/999"),
        ("mean([999/1000,999/1000])", .decimal, .measurement, "0.999"),
        ("mean([1000/999,1000/999])", .decimal, .measurement, "1.001"),
        ("mean([-1000/999,-1000/999])", .decimal, .measurement, "−1.001"),
        ("mean([1000,1000])", .exact, .canonical, "1000"),
        ("stdev([1,2,6])", .decimal, .measurement, "2.64575"),
    ]
    for (source, form, rule, copy) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == form && result.selectedBy == rule, Comment(rawValue: source))
        #expect(result.view?.copyText == copy, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact, Comment(rawValue: source))
    }
}

@Test func authoredDecimalInUnitsAndOperationsDoesNotLeak() async {
    let resolver = Resolver()
    for source in ["100 km/h to m/s", "100.0 km/h to m/s", "1e2 km/h to m/s"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .decimal && result.selectedBy == .measurement, Comment(rawValue: source))
        #expect(result.view?.text == "≈ 27.7778 m/s" && result.view?.copyText == "27.7778 m/s")
        let exact = await resolver.view(FormRequest(.exact), of: result)
        #expect(exact.view?.copyText == "250/9 m/s" && exact.view?.displayFidelity == .exact)
    }
    let canonical: [(String, FormID)] = [
        ("5.0 in to cm", .exact), ("90 deg to rad", .exact), ("1.5 m", .exact),
        ("0.1 to percent", .exact), ("1e-1 to percent", .exact),
        ("min(0.5,1e0)", .fraction), ("1 + (2^(0.5+0.5))", .exact),
        ("2^+2e0", .exact), ("2^(-1.0)", .fraction), ("2^2.0^1.0", .exact), ("2^√.25", .exact),
    ]
    for (source, form) in canonical {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == form && result.selectedBy == .canonical, Comment(rawValue: source))
    }
    let degrees = await resolver.evaluate(EvaluationInput("1 rad to deg"))
    #expect(degrees.view?.text == "≈ 57.2958°" && degrees.selectedBy == .measurement)
}

@Test func approximateOperandsNeverAcquireExactViews() async {
    let resolver = Resolver()
    for source in ["sin(1)", "≈ 0.375", "≈ 2", "0.1+sin(1)", "1e-1+sin(1)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.retainedFidelity == .rounded, Comment(rawValue: source))
        #expect(result.view?.displayFidelity == .rounded, Comment(rawValue: source))
        for form in [FormID.exact, .fraction] {
            #expect(!(result.rowForms + result.namedForms).contains(form), Comment(rawValue: source))
            let requested = await resolver.view(FormRequest(form), of: result)
            #expect(requested.status.info?.code == "form-not-applicable", Comment(rawValue: source))
            #expect(requested.view?.displayFidelity == .rounded, Comment(rawValue: source))
        }
    }
    for source in ["1e-1 ± 0.01", "(5±1) in to cm"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selectedBy == .canonical && result.view?.text.contains("±") == true, Comment(rawValue: source))
    }
}

@Test func matrixAndSolutionsIgnoreDecimalLeaves() async {
    let resolver = Resolver()
    let sources = ["[0.5,1/3]", "[0.5,1e0;1/3,1.25]", "solve x^2=0.25 for x"]
    for source in sources {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .exact && result.selectedBy == .canonical, Comment(rawValue: source))
        #expect(result.view?.displayFidelity == .exact, Comment(rawValue: source))
    }
}

@Test @MainActor func automaticFormsFormatRetainedValuesAndResetOnEdit() async {
    let evaluations = Mutex(0)
    let model = BarModel(engine: Engine(observeNative: { job in
        if job == .evaluate { evaluations.withLock { $0 += 1 } }
    }))
    model.input = "0.375"
    await model.waitForEvaluation()
    #expect(model.shownForm == .decimal && model.copyText == "0.375")
    #expect(model.cycleForm(by: -1))
    await model.waitForEvaluation()
    #expect(model.shownForm == .fraction && model.copyText == "3/8")
    #expect(evaluations.withLock { $0 } == 1)
    model.input = "0.125"
    await model.waitForEvaluation()
    #expect(model.shownForm == .decimal && model.copyText == "0.125")
}

@Test func automaticNotationsRoundOnceAndUseRoundedMagnitude() async {
    let resolver = Resolver()
    let cases: [(String, String, Fidelity)] = [
        ("0.000001", "1 × 10⁻⁶", .exact),
        ("999999.99999999999999999999", "≈ 1 × 10⁶", .rounded),
        ("1.23456789e-7", "1.23456789 × 10⁻⁷", .exact),
        ("1e1000", "1 × 10¹⁰⁰⁰", .exact),
        ("1.234567890123456789e0", "≈ 1.234567890123457 × 10⁰", .rounded),
        ("mean([999999.9,999999.9])", "≈ 1 × 10⁶", .rounded),
        ("mean([0.00099999999,0.00099999999])", "≈ 0.001", .rounded),
    ]
    for (source, answer, fidelity) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == answer && result.view?.displayFidelity == fidelity, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact, Comment(rawValue: source))
    }
}
