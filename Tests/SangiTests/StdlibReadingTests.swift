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

@Test func explicitAngleUnitsSurviveImplicitAngleModes() async {
    let resolver = Resolver()
    let reading = Reading("sin(x*rad)+sin(x°)+sin(x*turn)+sin(x*gon)")
    #expect(Set(reading.authoredAngles.values) == ["rad", "deg", "turn", "gon"])
    for degrees in [false, true] {
        var math = MathOptions()
        math.degrees = degrees
        for source in ["sin(30 deg)", "sin(30°)", "sin(pi/6 rad)"] {
            let answer = await resolver.evaluate(EvaluationInput(source, math: math))
            #expect(answer.view?.text == "1 ∕ 2" && answer.metadata.retainedFidelity == .exact, Comment(rawValue: source))
        }
        let turn = await resolver.evaluate(EvaluationInput("sin(1/4 turn)", math: math))
        let gon = await resolver.evaluate(EvaluationInput("sin(100 gon)", math: math))
        #expect(turn.view?.text == "1" && gon.view?.text == "1")
    }
}

@Test func authoredAngleUnitsSurviveBothSettings() async throws {
    let engine = Engine()
    for degrees in [false, true] {
        var math = MathOptions()
        math.degrees = degrees
        for (source, shown, copied) in [
            ("sin(x*rad)", "sin(x rad)", "sin(x*rad)"),
            ("sin(x°)", "sin(x°)", "sin(x*deg)"),
            ("sin(x*deg)", "sin(x°)", "sin(x*deg)"),
            ("sin(x*turn)", "sin(x tr)", "sin(x*turn)"),
            ("sin(x*gon)", "sin(x gra)", "sin(x*gon)")
        ] {
            let answer = await engine.evaluate(EvaluationInput(source, math: math))
            #expect(answer.view?.text == shown && answer.view?.copyText == copied, Comment(rawValue: source))
            #expect(answer.metadata.retainedFidelity == .exact)
            let value = try #require(answer.value)
            math.degrees.toggle()
            let formatted = await engine.format(FormRequest(.exact), value: value, math: math)
            math.degrees.toggle()
            #expect(formatted.text == shown && formatted.tree?.exactCopy(.plain) == copied)
        }
    }
}

@Test func symbolicTrigCopyRoundTripsAcrossAngleModes() async throws {
    let resolver = Resolver()
    var degree = MathOptions()
    degree.degrees = true
    for (source, math, opposite, x, expected) in [
        ("sin(x*rad)", MathOptions(), degree, "pi/6", "1 ∕ 2"),
        ("sin(x*deg)", degree, MathOptions(), "30", "1 ∕ 2"),
        ("sin(x)", degree, MathOptions(), "30", "1 ∕ 2"),
        ("sin(x*turn)", MathOptions(), degree, "1/4", "1"),
        ("sin(x*gon)", degree, MathOptions(), "100", "1"),
    ] {
        let answer = await resolver.evaluate(EvaluationInput(source, math: math))
        let copy = try #require(answer.view?.copyText)
        let replay = await resolver.evaluate(EvaluationInput("replace(\(copy),x,\(x))", math: opposite))
        #expect(replay.view?.text == expected, Comment(rawValue: copy))
        #expect(replay.metadata.retainedFidelity == .exact)
    }
    let bare = await resolver.evaluate(EvaluationInput("sin(2x)"))
    #expect(bare.view?.text == "sin(2x)" && bare.view?.copyText == "sin(2*x)")
}

@Test func symbolicLogKeepsExactBase() async {
    let resolver = Resolver()
    for (source, shown, copied) in [
        ("log(x*y)", "log(xy)", "log(x*y)"),
        ("log(x*y,2)", "log(xy, 2)", "log(x*y, 2)"),
        ("log_2(x*y)", "log(xy, 2)", "log(x*y, 2)"),
        ("log2(x*y)", "log(xy, 2)", "log(x*y, 2)"),
    ] {
        let answer = await resolver.evaluate(EvaluationInput(source))
        #expect(answer.view?.text == shown && answer.view?.copyText == copied, Comment(rawValue: source))
        #expect(answer.metadata.retainedFidelity == .exact)
    }
    let numeric = await resolver.evaluate(EvaluationInput("replace(log(x,2),x,8)"))
    #expect(numeric.view?.text == "3")
    let invalid = await resolver.evaluate(EvaluationInput("log(x,x-x+1)"))
    #expect(invalid.status.validity == .undefined)
}

@Test func degreeDerivativeHasExactChainFactor() async throws {
    let engine = Engine()
    var math = MathOptions()
    math.degrees = true
    let degrees = await engine.evaluate(EvaluationInput("diff(sin(x),x)", math: math))
    #expect(degrees.view?.text == "(π ∕ 180) ⋅ cos(x)", Comment(rawValue: degrees.view?.text ?? ""))
    #expect(degrees.metadata.retainedFidelity == .exact)
    let copy = try #require(degrees.view?.copyText)
    let shorthand = await engine.evaluate(EvaluationInput("d/dx sin(x)", math: math))
    #expect(shorthand.view?.text == degrees.view?.text && shorthand.view?.copyText == copy)
    for settings in [math, MathOptions()] {
        let symbolic = await engine.evaluate(EvaluationInput(copy, math: settings))
        #expect(symbolic.metadata.retainedFidelity == .exact)
        let substituted = await engine.evaluate(EvaluationInput("replace(\(copy),x,90)", math: settings))
        let direct = await engine.evaluate(EvaluationInput("diff(sin(deg*x),x,1,90)", math: settings))
        for result in [substituted, direct] {
            #expect(result.view?.text == "0" && result.metadata.retainedFidelity == .exact)
        }
    }
    let radians = await engine.evaluate(EvaluationInput("diff(sin(x),x)"))
    #expect(radians.view?.text == "cos(x)" && radians.view?.copyText == "cos(x)")
    let integral = await engine.evaluate(EvaluationInput("integrate(sin(x),x)", math: math))
    #expect(integral.status.validity == .unsupported)
    #expect(integral.status.info?.message == "Symbolic trig calculus in degrees isn't supported yet")
    let warning = await engine.evaluate("integrate(sin(x),x)", math: math)
    #expect(!warning.isError && warning.message == integral.status.info?.message)
    let nested = await engine.evaluate(EvaluationInput("1+diff(sin(x*rad),x)", math: math))
    #expect(nested.status.validity == .unsupported)
    let nestedRadians = await engine.evaluate(EvaluationInput("1+diff(sin(x*rad),x)"))
    #expect(nestedRadians.status.info?.message == "Couldn't differentiate this angle exactly")
}

@Test func mixedAuthoredAndImplicitTrigKeepsBoth() async throws {
    let resolver = Resolver()
    var math = MathOptions()
    math.degrees = true
    let answer = await resolver.evaluate(EvaluationInput("sin(x)+sin(x*rad)", math: math))
    #expect(answer.view?.text.contains("sin(x)") == true)
    #expect(answer.view?.text.contains("sin(x rad)") == true)
    let copy = try #require(answer.view?.copyText)
    #expect(copy.contains("sin(x*deg)") && copy.contains("sin(x*rad)"))
    let replay = await resolver.evaluate(EvaluationInput("replace(\(copy),x,30)"))
    let expected = await resolver.evaluate(EvaluationInput("sin(30 deg)+sin(30 rad)"))
    #expect(replay.view?.text == expected.view?.text)
    let compound = await resolver.evaluate(EvaluationInput("sin(x*deg+pi/6*rad)", math: math))
    let compoundCopy = try #require(compound.view?.copyText)
    #expect(compoundCopy.contains("*deg") && compoundCopy.contains("*rad"))
    #expect(compound.metadata.retainedFidelity == .exact)
    let compoundReplay = await resolver.evaluate(EvaluationInput("replace(\(compoundCopy),x,0)"))
    #expect(compoundReplay.view?.text == "1 ∕ 2")
    let pole = await resolver.evaluate(EvaluationInput("replace(tan(x)*cos(x),x,90)", math: math))
    #expect(pole.status.validity == .undefined)
}
