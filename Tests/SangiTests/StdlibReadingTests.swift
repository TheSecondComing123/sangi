import Foundation
import Testing
@testable import Sangi

@Test func completeSolveBindersDoNotOfferWordCompletion() {
    #expect(Completion.atEnd(of: "solve (x+1)^2=4 for x") == nil)
    #expect(Completion.atEnd(of: "solve x^3=2 on [0, 2] for x") == nil)
    #expect(Completion.atEnd(of: "solve (x+1)^2=4 for x as la") == .target(source: "solve (x+1)^2=4 for x", prefix: "la"))
}

@Test @MainActor func comparisonQuestionsAndParenthesizedDerivativePhrases() async {
    let engine = Engine()
    let comparison = await engine.evaluate("is (1/3+2/3)^11 = 1?")
    #expect(comparison.intent == .compare && comparison.text == "true")
    let freeComparison = await engine.evaluate("is x = 1?")
    #expect(freeComparison.intent == .compare && freeComparison.text.isEmpty)
    #expect(await engine.evaluate("is 97 prime?").text == "true")

    let derivative = await engine.evaluate("differentiate ((x+1)^3-7) with respect to x")
    #expect(derivative.text == (await engine.evaluate("diff((x+1)^3-7,x)")).text)
    #expect(!derivative.isError && !derivative.text.isEmpty)
    #expect(derivative.wordSpans.contains { $0.kind == .symbol })
    #expect(InputSyntax("differentiate ((x+1)^3-7) with respect to x", wordSpans: derivative.wordSpans).nodes.last == .variable("x"))
    #expect(await engine.evaluate("differentiate (x^2,x)").text == "2x")
}

@Test func repetendRequiresLiteralAdjacency() async {
    let engine = Engine()
    for (source, expected) in [
        ("0.(3)", "1 ∕ 3"), ("0.1(6)", "1 ∕ 6"), ("0.(03)", "1 ∕ 33"),
        ("0.1 (6)", "3 ∕ 5"), ("0.1*6", "3 ∕ 5"), ("0.1( 6 )", "3 ∕ 5"),
        ("0.1(6+1)", "7 ∕ 10"), ("2(3)", "6"), ("0x1.8(2)", "3"),
        ("0o10.4(9)", "153 ∕ 2"), ("0b10.1(6)", "15"), ("0x1p2.1(6)", "12 ∕ 5"),
        ("-2.0(3)", "−61 ∕ 30"), (".1(6)", "1 ∕ 6"), ("0.(9)", "1"),
        ("1.25(0)", "5 ∕ 4"), ("0.(0)", "0")
    ] {
        #expect(await engine.evaluate(source).text == expected, Comment(rawValue: source))
    }
    var math = MathOptions()
    math.implicitMultiplication = false
    #expect(await engine.evaluate("0.1(6)", math: math).text == "1 ∕ 6")
    #expect(await engine.evaluate("0.1 (6)", math: math).message == "Use * for multiplication")
    #expect(await engine.evaluate("0.4(9) 2").message == "Missing operator")
    #expect(Reading.numbers("0,16(6)", decimalComma: true).1?.fix?.replacement == ".")
    #expect(Reading.numbers("[0,(3), 0.5]", decimalComma: true).0 == "[0,(3), 0.5]")
}

@Test func repetendCopyRoundTripsExactly() async {
    let resolver = Resolver()
    let engine = Engine()
    for (source, expected, unicode, fraction) in [
        ("1/6", "0.1(6)", "0.1¯6", "1 ∕ 6"), ("10/21", "0.(476190)", "0.¯476190", "10 ∕ 21"),
        ("-1/33", "−0.(03)", "−0.¯03", "−1 ∕ 33")
    ] {
        let result = await resolver.evaluate(EvaluationInput(source, request: FormRequest(.decimal)))
        #expect(result.view?.displayFidelity == .exact)
        #expect(result.copyText(style: .plain) == expected)
        #expect(result.copyText(style: .unicode) == unicode)
        for copy in [expected, unicode] {
            #expect(await engine.evaluate(copy).text == fraction)
        }
    }
}

@Test func repetendReadingDistinguishesNestedListsAndWhitespace() async {
    let engine = Engine()
    let list = await engine.evaluate("[[0.(3), 0.5], [0.1 (6), 0.1(6)]]")
    #expect(list.tree == (await engine.evaluate("[[1/3, 1/2], [3/5, 1/6]]")).tree)
    #expect(await engine.evaluate("2*0.(3) + 1/3").text == "1")
    #expect(await engine.evaluate("2/0.(3)").text == "6")
    #expect(await engine.evaluate("27^0.(3)").text == "3")
    #expect(await engine.evaluate("total([0.1(6),0.(3),0.5])").text == "1")
    #expect(await engine.evaluate("total([0,0.4(9)])").text == "1 ∕ 2")
    #expect(await engine.evaluate("integral(x,0,0.4(9),x)").text == "1 ∕ 8")
    #expect(await engine.evaluate("0.(3) == 1/3").text == "true")
    #expect(await engine.evaluate(#""0.1(6)""#).text == #""0.1(6)""#)
}

@Test func repetendOperandsPreserveUnitsAndBareFunctionPrecedence() async {
    let engine = Engine()
    for (source, ordinary) in [
        ("round 0.4(9) 2", "round(1/2,2)"),
        ("sin 0.4(9)°", "sin 0.5°"), ("sin 0.4(9) degrees", "sin 0.5 degrees"),
        ("sin 0.4(9)^2", "sin 0.5^2"), ("cos 0.4(9)pi", "cos 0.5pi"),
        ("sin -0.4(9)%", "sin -0.5%"), ("√0.4(9)m", "√0.5m"),
        ("1/0.4(9)m", "1/0.5m"), ("3 choose 0.(9)", "3 choose 1"),
        ("0.(9) choose 1", "1 choose 1")
    ] {
        let result = await engine.evaluate(source)
        let reference = await engine.evaluate(ordinary)
        #expect(!result.isError && !reference.isError && result.tree == reference.tree, Comment(rawValue: source))
    }
}

@Test @MainActor func spokenAndTypesetRepetendMatchRetainedRational() async {
    let input = "0.1(6)"
    let syntax = InputSyntax(input)
    #expect(syntax.hasFormatting && syntax.hasRepetend)
    #expect(syntax.nodes == [.number("0.1¯6")])
    #expect(syntax.spoken == "0.1, then 6 repeating")
    #expect(!InputSyntax("0.1 (6)").hasRepetend)
    #expect(InputSyntax("[0.(3), 0.5]").spoken.contains("0.3 repeating"))
    let resolver = Resolver()
    let result = await resolver.evaluate(EvaluationInput(input))
    #expect(result.selected == .decimal && result.selectedBy == .notationDecimal)
    #expect(result.view?.tree?.spoken == syntax.spoken)
    #expect(result.metadata.retainedFidelity == .exact)
    let fraction = await resolver.view(FormRequest(.fraction), of: result)
    #expect(fraction.view?.text == "1 ∕ 6")
}

@Test @MainActor func oldRecentRepetendSpellingUsesCurrentGrammar() async throws {
    let model = barWithTestEditor()
    let oldAnswer = await Engine().evaluate("0.1 (6)", captureValue: true, canonical: true)
    let snapshot = try #require(oldAnswer.value?.snapshot)
    let retained = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .exact,
                                          interpretation: .init(expression: "3/5", degrees: false, caretIsXOR: false),
                                          form: .decimal)
    for (source, payload, fraction) in [
        ("0.1(6)", nil, "1 ∕ 6"), ("1_234.1(6)", retained, "7405 ∕ 6"), ("0.1(6)", retained, "1 ∕ 6")
    ] {
        let old = RecentEntry(source, oldAnswer, retained: payload)
        let data = try JSONEncoder().encode(old)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "usesRepetendGrammar")
        let saved = try JSONDecoder().decode(RecentEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        model.input = ""
        model.reuse(saved)
        await model.waitForEvaluation()
        #expect(model.input == source && model.shownForm == .decimal && model.answer.hasSuffix(".1¯6"))
        model.select(.fraction)
        await model.waitForEvaluation()
        #expect(model.answer == fraction)
    }
    model.submit()
    await model.waitForEvaluation()
    let current = try #require(model.recent.first)
    model.reuse(current)
    await model.waitForEvaluation()
    #expect(model.shownForm == .fraction && model.answer == "1 ∕ 6")
}

@Test func repetendSizeAndEllipsisDiagnostics() async {
    let engine = Engine()
    let boundary = String(repeating: "3", count: 999)
    #expect(await engine.evaluate("0.(\(boundary))").text == "1 ∕ 3")
    let tooLong = await engine.evaluate("0.(\(boundary)3)")
    #expect(tooLong.isError && tooLong.message == "Use at most 1000 digits in a repeating decimal")
    for source in ["0.1666...", "0.1666…", "0.1666 ...", "0.1666 …", "abs(0.1666...)"] {
        let answer = await engine.evaluate(source)
        #expect(answer.isError && answer.message == "Mark the repeating digits, e.g. 0.1(6)")
    }
    #expect(await engine.evaluate("0.5...2.5").text == "[(1 ∕ 2)  (3 ∕ 2)  (5 ∕ 2)]")
    #expect(await engine.evaluate("0.5…1.5").text == "[(1 ∕ 2)  (3 ∕ 2)]")
    #expect(await engine.evaluate("1.5 ... -1.5").text == "[(3 ∕ 2)  (1 ∕ 2)  (−1 ∕ 2)  (−3 ∕ 2)]")
    #expect(await engine.evaluate("[0.5...2.5,3]").text == "[(1 ∕ 2)  (3 ∕ 2)  (5 ∕ 2)  3]")
}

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
    #expect(await Engine().evaluate("x^2-1 for x").text == "x = ±1")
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
    #expect(await engine.evaluate("roots(t^2-4)", bindings: values).text == "t = ±2")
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

@Test func registryClaimsFormsBeforeUnitFallback() async {
    #expect(Set(Words.forms.map(\.id)) == Set(FormID.allCases))
    #expect(Words.forms.allSatisfy { $0.label.count <= ($0.id == .continuedFraction ? 18 : 17) && $0.description.count <= 40 })
    #expect(Reading("255 in frac").writtenForm == .fraction)
    let complex = await Resolver().evaluate(EvaluationInput("1+i to exponential"))
    #expect(complex.metadata.kind == .complex && complex.selected == .exponential && complex.view?.text == "√2e^(iπ/4)")
    #expect(complex.status.info == nil)
    for (source, id) in [
        ("1234 as exponential", FormID.scientific),
        ("6.02e23 as standard form", .scientific),
        ("(x+1)^2 as standard form", .expanded),
        ("(x^3+2)/(x-1) to long division", .longDivision),
        ("(x^3+2)/(x-1) as mixed", .longDivision),
    ] {
        let result = await Resolver().evaluate(EvaluationInput(source))
        #expect(result.selected == id, Comment(rawValue: source))
    }
}

@Test func connectorTargetsCommitOnlyCompleteRegisteredPhrases() async {
    let engine = Engine()
    for source in ["255 as hex", "255 in hex", "255 to hex", "255 into hexadecimal", "255->hex", "255→hex"] {
        #expect(await engine.evaluate(EvaluationInput(source)).selected == .hex, Comment(rawValue: source))
    }
    #expect(Reading("1/(x^2-1) in partial  fractions").writtenForm == .partialFractions)
    #expect(Reading("length(\"255 to hex\")").writtenForm == nil)
    #expect(Reading("mean([255, 'as binary'])").writtenForm == nil)
    #expect(Reading("sum(255 to binary)").writtenForm == nil)
    let draft = await engine.evaluate("255 as partial", canonical: true, allowPartialTargets: true)
    #expect(draft.draftTarget && draft.text == "255" && draft.wordSpans.isEmpty)
    #expect(await engine.evaluate(EvaluationInput("255 as partial")).status.validity == .invalidInput)
    #expect(await engine.evaluate(EvaluationInput("255 in hexx")).status.info?.message ==
            "Unknown form or unit `hexx`. Did you mean `hex`?")
    #expect(await engine.evaluate(EvaluationInput("255 to")).status.info?.code == "missing-target")
    #expect(await engine.evaluate(EvaluationInput("255 as base")).status.validity == .invalidInput)
}

@Test func bothInchReadingsRoundTrip() async {
    let engine = Engine()
    #expect(Reading("5 in in cm").expression == "5 in to cm")
    #expect(Reading("5 cm in in").expression == "5 cm to in")
    #expect(await engine.evaluate("5 in in cm to in").text == "5 in")
    #expect(await engine.evaluate("5 cm in in to cm").text == "5 cm")
    #expect(await engine.evaluate("5 in in in").text == "5 in")
    #expect(await engine.evaluate("5 in in in as exact").text == "5 in")
    #expect(await engine.evaluate(EvaluationInput("5 in in factored")).status.info?.code == "form-not-applicable")
    #expect(await engine.evaluate("5 cm in in as exact").text == "(250 ∕ 127) in")
    #expect(await engine.evaluate("5'10\" to cm as exact").text == "177.8 cm")
    #expect(await engine.evaluate("5 N (2)").text == "10 N")
    #expect(Reading.pendingConversionSource(in: "5 m^2 in") == "5 m^2")
    #expect(Reading.pendingConversionSource(in: "5 m^(-2) in") == "5 m^(-2)")
    #expect(Reading.pendingConversionSource(in: "2^3 in") == nil)
    #expect(await engine.evaluate("5 in / s").text == "5 in ∕ s")
}

@Test func unitChainThenViewPreservesConvertedValue() async throws {
    let resolver = Resolver()
    let exact = await resolver.evaluate(EvaluationInput("100 km/h to m/s as exact"))
    #expect(exact.metadata.kind == .quantity && exact.selected == .exact)
    #expect(exact.view?.copyText == "250/9 m/s")
    let decimal = await resolver.view(FormRequest(.decimal), of: exact)
    #expect(decimal.metadata.kind == .quantity && decimal.selected == .decimal)
    #expect(try #require(decimal.view?.copyText) == "27.(7) m ∕ s")
    #expect(decimal.value === exact.value)
    let chained = await resolver.evaluate(EvaluationInput("5 ft to cm to mm"))
    #expect(chained.view?.copyText == "1524 mm")
    let incompatible = await resolver.evaluate(EvaluationInput("5 ft to kg to mm as exact"))
    #expect(incompatible.status.validity == .invalidInput)
}

@Test func viewGrammarReportsConflictAndFixRanges() throws {
    let source = "  what is 𝟐𝟓𝟓 as mixed as hex?"
    let reading = Reading(source)
    #expect(reading.formConflict)
    #expect(reading.diagnostic?.message == "Pick one: mixed or hex")
    let fix = try #require(reading.diagnostic?.fix)
    let range = try #require(Range(fix.range, in: source))
    var repaired = source
    repaired.replaceSubrange(range, with: fix.replacement)
    #expect(repaired == "  what is 𝟐𝟓𝟓 as hex?")
    let unitSteps = "5 ft as hex to cm as exact"
    let edit = try #require(Reading(unitSteps).diagnostic?.fix)
    var conversion = unitSteps
    conversion.replaceSubrange(try #require(Range(edit.range, in: unitSteps)), with: edit.replacement)
    #expect(conversion == "5 ft to cm as exact")
    #expect(Reading("255 as base 3 as base 5").diagnostic?.message == "Pick one: base 3 or base 5")
    #expect(Reading("255 as rounded as hex").diagnostic?.message == "Pick one: rounded or hex")
    #expect(Reading("7 mod 3 as hex as binary").diagnostic?.fix?.label == "Keep binary")
    let command = "factor of 360 as hex"
    let repair = try #require(Reading(command).diagnostic?.fix)
    #expect((command as NSString).replacingCharacters(in: repair.range, with: repair.replacement) == "360 as hex")
}

@Test @MainActor func fillerIsStrippedAndRangesKept() {
    let source = "  what  is 𝟐𝟓𝟓 in the binary notation?  "
    let reading = Reading(source)
    #expect(reading.expression == "255")
    #expect(reading.form == .binary)
    let syntax = InputSyntax(source, wordSpans: reading.wordSpans)
    #expect(syntax.nodes.filter {
        if case .filler = $0 { true } else { false }
    } == [.filler("what  is"), .filler("the"), .filler("notation"), .filler("?")])
    #expect(syntax.nodes.contains(.formWord("binary")))
    #expect(!InputSyntax(source).nodes.contains(.formWord("binary")))
    #expect(Reading("convert (x+1)^2 to factored form").expression == "(x+1)^2")
    #expect(Reading("5 in to cm").wordSpans.isEmpty)
    let unit = "express 1 rad as degrees notation"
    #expect(Reading(unit).wordSpans.map { (unit as NSString).substring(with: $0.range) } == ["express", "notation"])
    let derivative = "d/dx x^2 as latex"
    let derivativeSyntax = InputSyntax(derivative, wordSpans: Reading(derivative).wordSpans)
    #expect(derivativeSyntax.nodes.contains(.formWord("latex")))
    #expect(derivativeSyntax.nodes.first.map {
        if case .multiply(let source) = $0, case .divide? = source.first { true } else { false }
    } == true)
}

@Test func participleWhitelistOnly() async {
    let resolver = Resolver()
    let bare = await resolver.evaluate(EvaluationInput("255 hex"))
    #expect(bare.status.validity == .invalidInput)
    #expect(bare.status.info?.code == "form-needs-connector")
    #expect(Reading("255 hex").diagnostic?.fix?.replacement == "255 in hex")
    let unicode = "𝟐𝟓𝟓 hex"
    let repair = Reading(unicode).diagnostic?.fix
    #expect(repair.map { (unicode as NSString).replacingCharacters(in: $0.range, with: $0.replacement) } == "𝟐𝟓𝟓 in hex")
    #expect(await resolver.evaluate(EvaluationInput("x^2-1 factored")).selected == .factored)
    #expect(await resolver.evaluate(EvaluationInput("(x+1)^3 expanded")).selected == .expanded)
    #expect(Reading("5 in").diagnostic == nil)
}

@Test func nestedVerbIsAFunctionValue() async {
    let engine = Engine()
    #expect(await engine.evaluate("factor(360)+1").text == "361")
    #expect(await engine.evaluate(EvaluationInput("factor 360")).selected == .factored)
    #expect(await engine.evaluate(EvaluationInput("simplify(x+1)")).status.info?.code == "no-supported-rewrite")
    let changed = await engine.evaluate(EvaluationInput("simplify(sin(x)^2+cos(x)^2)"))
    #expect(changed.view?.text == "1" && changed.status.info == nil)
}

@Test func primeAliasIsIntegerOnly() async {
    let resolver = Resolver()
    #expect(await resolver.evaluate(EvaluationInput("36 as prime")).selected == .factored)
    let algebra = await resolver.evaluate(EvaluationInput("x^2-1 as prime"))
    #expect(algebra.selected == .expanded && algebra.status.info?.code == "form-not-applicable")
    #expect(await resolver.evaluate(EvaluationInput("x^2-1 as factored")).selected == .factored)
}

@Test func invOverloadsAndAliasesResolveTheirOwnKinds() async throws {
    let inverse = try #require(LibraryEntry.bySpelling["inv"])
    #expect(Set(inverse.map(\.id)).count == 3)
    #expect(Set(inverse.map(\.template)) == ["inv(matrix)", "inv(a, m)", "inv(matrix, m)"])
    let resolver = Resolver()
    for entry in inverse {
        let result = await resolver.evaluate(EvaluationInput(entry.example))
        #expect(result.status.successful)
        #expect(result.metadata.kind == (entry.operand == .matrix ? .matrix : .integer))
    }
    #expect(LibraryEntry.byName["choose"]?.name == "nCr")
    #expect(LibraryEntry.byName["perm"]?.name == "nPr")
    #expect(LibraryEntry.byName["frac"]?.name == "fpart")
    #expect(LibraryEntry.byName["rk"]?.name == "rank")
    #expect(LibraryEntry.byName["dist"]?.name == "distance")
    #expect(!LibraryEntry.entries.contains { ["rk", "dist", "N", "frac"].contains($0.name) })
}

@Test func samplecovIsNotRegistered() async {
    #expect(LibraryEntry.byName["samplecov"] == nil)
    #expect(LibraryEntry.byName["n"] == nil)
    let engine = Engine()
    #expect(await engine.evaluate("samplecov([1,2,3],[3,2,1])").isError)
    #expect(await engine.evaluate("N(1/3)").isError)
    #expect(await engine.evaluate("fpart(-8/3)").text == "−2 ∕ 3")
    #expect(await engine.evaluate("frac(-8/3)").text == "−2 ∕ 3")
}
