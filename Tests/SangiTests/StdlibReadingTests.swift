import Testing
@testable import Sangi

@Test func lineIntentRoutesExplicitComparisonBeforeAssignment() async {
    let engine = Engine()
    for (input, answer) in [
        ("2==2", "true"), ("2!=2", "false"), ("2<3", "true"), ("2>3", "false"),
        ("2≤2", "true"), ("2>=3", "false"), ("0.1+0.2=0.3", "true"), ("1 << 4 = 16", "true"),
    ] {
        let result = await engine.evaluate(input, previewAssignment: true)
        #expect(result.intent == .compare && result.text == answer, Comment(rawValue: input))
    }
    #expect(Reading.assignment(in: "x = 2 for x") == nil)
    #expect(Reading.assignment(in: "x = 2 < 3") == nil)
    #expect(Reading.assignment(in: "x = (2 == 2)")?.name == "x")
    #expect(await engine.evaluate(EvaluationInput("0/0=0/0")).status.validity == .undefined)
    #expect(await engine.evaluate(EvaluationInput("mod(1,0)==mod(1,0)")).status.validity == .undefined)
    #expect(await engine.evaluate(EvaluationInput("5 m + 3 kg == 5 m + 3 kg")).status.validity == .undefined)
}

@Test func assignmentPreviewCannotCommitFromCLI() async {
    let resolver = Resolver()
    let preview = await resolver.evaluate(EvaluationInput("x=2"))
    #expect(preview.intent == .assign(name: "x", rhs: "2"))
    #expect(preview.view?.text == "2")
    let after = await resolver.evaluate(EvaluationInput("x"))
    #expect(after.intent == .evaluate && after.view?.text == "x")
}

@Test @MainActor func assignmentOnlyCommitsOnSubmit() async {
    let model = barWithTestEditor()
    model.input = "x=2"
    await model.waitForEvaluation()
    #expect(model.answer == "2" && model.note == "↩ sets x" && model.variables.isEmpty)
    model.input = "3+4"
    await model.waitForEvaluation()
    #expect(model.note == nil && model.variables.isEmpty)
    model.input = "x=2"
    // Return can arrive before the preview finishes.
    model.submit()
    await model.waitForEvaluation()
    #expect(model.input.isEmpty && model.variables.map(\.name) == ["x"])
    #expect(model.variables.first?.answer.text == "2")
}

@Test @MainActor func explicitSolveBeatsAssignment() async {
    let model = barWithTestEditor()
    model.input = "x=2"
    await model.waitForEvaluation()
    model.submit()
    for source in ["solve x=3 for x", "x=3 for x", "solve(x=3,x)"] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.answer == "x = 3" && model.note == nil)
        model.submit()
        #expect(model.variables.first?.answer.text == "2")
    }
    model.input = "x=3 for x to latex"
    await model.waitForEvaluation()
    #expect(model.shownForm == .latex && model.note == nil && model.variables.first?.answer.text == "2")
}

@Test @MainActor func comparisonUsesExistingBindings() async {
    let model = barWithTestEditor()
    model.input = "x=2"
    await model.waitForEvaluation()
    model.submit()
    for (source, answer) in [("x==2", "true"), ("x!=2", "false"), ("x+1=3", "true")] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.answer == answer && model.copyText == answer)
    }
    #expect(model.variables.first?.answer.text == "2")
}

@Test @MainActor func contextualTargetsShadowSessionBindings() async {
    let model = barWithTestEditor()
    model.input = "t=5"
    await model.waitForEvaluation()
    model.submit()
    model.input = "solve 2t+3=7 for t"
    await model.waitForEvaluation()
    #expect(model.answer == "t = 2")
    model.submit()
    model.input = "t"
    await model.waitForEvaluation()
    #expect(model.answer == "5")
}

@Test func contextualParametersBeatUnitSplitting() async {
    let result = await Resolver().evaluate(EvaluationInput("det([a,b;c,d])"))
    #expect(result.metadata.kind == .other)
    #expect(result.view?.text == "ad − bc" && result.view?.copyText == "a*d - b*c")
    let rearranged = await Engine().evaluate("solve y=m*x+b for x")
    #expect(rearranged.text == "x = (y − b) ∕ m")
    #expect(await Engine().evaluate("solve y=mx+b for x").text == rearranged.text)
    #expect(await Engine().evaluate("det([a,0;0,1])=3").text == "a = 3")
    #expect(await Engine().evaluate("det([max,1;2,3])").text == "3 max − 2")
    #expect(await Engine().evaluate("x^2-1 for x").text == "x = −1, 1")
}

@Test func reservedConstantsStayConstants() async {
    let engine = Engine()
    #expect(await engine.evaluate("det([π,e;i,1])").text == "π − ie")
    #expect(await engine.evaluate("solve t+pi+e+i-i=pi+e+2 for t").text == "t = 2")
}

@Test func bindingScopeDoesNotEscapeOperand() async throws {
    let engine = Engine()
    let five = try #require(await engine.evaluate("5", captureValue: true).value)
    let values = ["t": five]
    #expect(await engine.evaluate("diff(t^2,t,1,t)+t", bindings: values).text == "15")
    #expect(await engine.evaluate("integral(t,0,t,t)+t", bindings: values).text == "35 ∕ 2")
    #expect(await engine.evaluate("sum(t,1,t,t)+t", bindings: values).text == "20")
}

@Test func scopedSymbolsKeepUnitsAndNestedBinderBoundaries() async throws {
    let engine = Engine()
    let five = try #require(await engine.evaluate("5", captureValue: true).value)
    let values = ["m": five, "kPa": five, "t": five]
    #expect(await engine.evaluate("1 kPa to Pa", bindings: values).text == "1000 Pa")
    #expect(await engine.evaluate("3 m", bindings: values).text == "3 m")
    #expect(await engine.evaluate("det([3 m,0;0,2])", bindings: values).text == "6 m")
    #expect(await engine.evaluate("det([2 °C,0;0,1])", bindings: values).text == "2 °C")
    #expect(await engine.evaluate("det([2 °F,0;0,1])", bindings: values).text == "2 °F")
    #expect(await engine.evaluate("sum(sum(t,1,t,t),1,3,t)+t", bindings: values).text == "15")
    #expect(await engine.evaluate("product(t,1,3,t)+t", bindings: values).text == "11")
    #expect(await engine.evaluate("sum(sum('x',1,'x','x'),1,3,'x')").text == "10")
    #expect(await engine.evaluate("diff(diff(x^3,x),x)").text == "6x")
    #expect(await engine.evaluate("sum(diff(k^2,k,1,k),1,3,k)").text == "12")
    #expect(await engine.evaluate("roots(t^2-4)", bindings: values).text == "t = −2, 2")
}

@Test func chainedEqualitiesHaveAnExplicitDiagnostic() async {
    let engine = Engine()
    for source in ["1=1=1", "x=2=3", "solve(x=1=2,x)"] {
        let answer = await engine.evaluate(source, previewAssignment: true)
        #expect(answer.isError && answer.message == "Use == to compare")
    }
    #expect(await engine.evaluate("sum(k^2,1,10,k)=385").text == "true")
}
