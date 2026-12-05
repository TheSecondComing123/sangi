import CQalc
import Foundation
import Synchronization
import Testing
@testable import Sangi

private let complexRow: [FormID] = [.rectangular, .polar, .exponential, .decimal, .latex, .code]

@Test func rectangularUsesRealFirst() async {
    let resolver = Resolver()
    for expression in ["e^(i*pi/3)", "exp(i*pi/3)", "exp(i*pi/3) as cartesian",
                       "exp(i*pi/3) to rect", "exp(i*pi/3) as a+bi", "exp(i*pi/3) as standard form"] {
        let result = await resolver.evaluate(EvaluationInput(expression))
        #expect(result.metadata.kind == .complex)
        #expect(result.selected == .rectangular && result.rowForms == complexRow)
        #expect(result.view?.text == "1 ∕ 2 + (√(3) ∕ 2)i")
        #expect(result.view?.copyText == "1/2 + (sqrt(3)/2)*i")
    }
    let root = await resolver.evaluate(EvaluationInput("sqrt(1-i)"))
    #expect(root.selected == .rectangular && root.view?.displayFidelity == .exact)
    #expect(root.view?.text == "√(2 + 2 ⋅ √(2)) ∕ 2 − (√(2 ⋅ √(2) − 2) ∕ 2)i")
}

@Test func roundTripPolarAndExponentialInBothAngleModes() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for authoredDegrees in [false, true] {
        var authored = MathOptions()
        authored.degrees = authoredDegrees
        for form: FormID in [.polar, .exponential] {
            let exact = await resolver.evaluate(EvaluationInput("-1-i", request: FormRequest(form), math: authored))
            #expect(exact.view?.displayFidelity == .exact)
            let copy = try #require(exact.view?.copyText)
            for replayDegrees in [false, true] {
                var replay = MathOptions()
                replay.degrees = replayDegrees
                let restored = await resolver.evaluate(EvaluationInput(copy, math: replay))
                #expect(restored.metadata.retainedFidelity == .exact)
                #expect(restored.view?.text == "−1 − i")
            }
        }
        let approximate = await resolver.evaluate(EvaluationInput("3+4i as exponential", math: authored))
        #expect(approximate.view?.displayFidelity == .rounded)
        #expect(approximate.metadata.retainedFidelity == .exact)
        let roundedCopy = try #require(approximate.view?.copyText)
        for replayDegrees in [false, true] {
            var replay = MathOptions()
            replay.degrees = replayDegrees
            for (function, expected) in [("re", 3.0), ("im", 4.0)] {
                let component = await engine.evaluate("\(function)(\(roundedCopy))", form: .decimal, math: replay)
                let actual = try #require(Double(component.text.replacingOccurrences(of: "−", with: "-")))
                // Radius times half the last shown radian digit bounds the error.
                #expect(abs(actual - expected) <= 5 * 0.00005)
            }
        }
    }
}

@Test func zeroMagnitudeHasNoPhaseForms() async {
    let resolver = Resolver()
    for source in ["0", "i-i", "3+4i-(3+4i)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(!result.rowForms.contains(.polar) && !result.rowForms.contains(.exponential))
        for form: FormID in [.polar, .exponential] {
            let refused = await resolver.evaluate(EvaluationInput(source, request: FormRequest(form)))
            #expect(refused.status.info?.code == "form-not-applicable")
            #expect(refused.status.info?.message == "\(form.label) needs a nonzero complex number")
            #expect(refused.view?.text == "0")
        }
    }
}

@Test func polarCopyUsesAuthoredUnitInBothModes() async {
    let resolver = Resolver()
    let radian = await resolver.evaluate(EvaluationInput("-1-i as polar"))
    #expect(radian.view?.copyText == "sqrt(2)*(cos((-3*pi/4)*rad)+i*sin((-3*pi/4)*rad))")
    var degrees = MathOptions()
    degrees.degrees = true
    let degree = await resolver.evaluate(EvaluationInput("-1-i as polar", math: degrees))
    #expect(degree.view?.copyText == "sqrt(2)*(cos(-135*deg)+i*sin(-135*deg))")
}

@Test func specialComplexPhasesUsePrincipalQuadrant() async {
    let resolver = Resolver()
    var math = MathOptions()
    math.degrees = true
    for (source, phase) in [
        ("2+sqrt(3)+i", 15), ("sqrt(3)+i", 30), ("1+i", 45), ("1+sqrt(3)*i", 60),
        ("1+(2+sqrt(3))*i", 75), ("i", 90), ("-1+i", 135), ("-2", 180),
        ("-1-i", -135), ("-i", -90), ("1-(2+sqrt(3))*i", -75),
        ("1-i", -45), ("sqrt(3)-i", -30), ("2+sqrt(3)-i", -15),
    ] {
        let result = await resolver.evaluate(EvaluationInput("\(source) as polar", math: math))
        let signed = String(phase).replacingOccurrences(of: "-", with: "−")
        #expect(result.view?.text.hasSuffix("∠\(signed)°") == true, Comment(rawValue: source))
        #expect(result.view?.displayFidelity == .exact, Comment(rawValue: source))
    }
    let nearSpecial = await resolver.evaluate(EvaluationInput("1+(1+1/10^14)*i as polar", math: math))
    #expect(nearSpecial.view?.displayFidelity == .exact)
    #expect(nearSpecial.view?.text.contains("atan2(") == true)
}

@Test func complexAliasesAndConditionCopy() async {
    let resolver = Resolver()
    for phrase in ["polar", "angle", "phasor", "magnitude and angle", "cis", "r∠θ"] {
        let result = await resolver.evaluate(EvaluationInput("1+i as \(phrase)"))
        #expect(result.selected == .polar, Comment(rawValue: phrase))
    }
    for phrase in ["exponential", "euler form", "exp form", "re^iθ"] {
        let result = await resolver.evaluate(EvaluationInput("-1-i to \(phrase)"))
        #expect(result.selected == .exponential, Comment(rawValue: phrase))
        #expect(result.view?.copyText == "sqrt(2)*exp(-3*i*pi/4)")
    }
    let guarded = await resolver.evaluate(EvaluationInput("(1+i)*(x/x) as polar"))
    #expect(guarded.metadata.conditions.first?.text == "x ≠ 0")
    #expect(guarded.view?.copyText?.hasSuffix("  (x ≠ 0)") == true)
    let refused = await resolver.evaluate(EvaluationInput("x+i as polar"))
    #expect(refused.status.info?.code == "form-not-applicable")
    let conflict = await resolver.evaluate(EvaluationInput("1+i as polar as exponential"))
    #expect(conflict.status.info?.code == "pick-one")
}

@Test func complexCopiesKeepAngleAndPowerConventions() async throws {
    let resolver = Resolver()
    var degrees = MathOptions()
    degrees.degrees = true
    let euler = await resolver.evaluate(EvaluationInput("exp(-i)", math: degrees))
    #expect(euler.view?.text == "cos(1) − sin(1)i")
    #expect(euler.view?.copyText == "cos(1*rad) - sin(1*rad)*i")
    #expect(euler.rowForms.contains(.code))
    let code = await resolver.view(FormRequest(.code), of: euler)
    #expect(code.view?.copyText == "math.cos(1) - math.sin(1)*1j")

    let unicode = await resolver.evaluate(EvaluationInput("-1-i as polar", copyStyle: .unicode))
    let unicodeCopy = try #require(unicode.view?.copyText)
    #expect(unicodeCopy.contains("√2") && unicodeCopy.contains("π") && unicodeCopy.contains("*rad"))
    #expect(await resolver.evaluate(EvaluationInput(unicodeCopy, math: degrees)).view?.text == "−1 − i")

    degrees.caretIsXOR = true
    let source = "2**(1/3)*(1+i)"
    for form: FormID in [.polar, .exponential] {
        let result = await resolver.evaluate(EvaluationInput(source, request: FormRequest(form), math: degrees))
        let copy = try #require(result.view?.copyText)
        #expect(copy.hasPrefix("2**(5/6)*"))
        let compare = await resolver.evaluate(EvaluationInput("(\(source))== (\(copy))", math: degrees))
        #expect(compare.view?.text == "true")
    }
}

@Test func phaseBoundsAndUnsupportedComplexValues() async throws {
    let resolver = Resolver()
    for degrees in [false, true] {
        var math = MathOptions()
        math.degrees = degrees
        for source in ["-1-1e-10*i as exponential", "-1+1e-10*i as exponential"] {
            let result = await resolver.evaluate(EvaluationInput(source, math: math))
            guard case .complexPhase(_, .number(let number), _) = result.view?.tree else {
                Issue.record("Expected a numeric phase for \(source)")
                continue
            }
            let phase = try #require(Double(number.replacingOccurrences(of: "−", with: "-")))
            #expect(phase > -Double.pi && phase <= Double.pi)
            #expect((phase < 0) == source.hasPrefix("-1-"))
        }
    }
    let infinite = await resolver.evaluate(EvaluationInput("inf*i"))
    #expect(!infinite.rowForms.contains(.polar) && !infinite.rowForms.contains(.exponential))
    let rounded = await resolver.evaluate(EvaluationInput("ln(-2) as exact"))
    #expect(rounded.status.info?.code == "form-not-applicable")
}

@Test func exactPolarPhaseCopiesAcrossAngleSettings() async throws {
    let resolver = Resolver()
    for authoredDegrees in [false, true] {
        var authored = MathOptions()
        authored.degrees = authoredDegrees
        for source in ["3+4i", "-3+4i", "-3-4i", "3-4i", "sqrt(3)+2i", "(sqrt(2)-sqrt(3))+i", "-1-1e-10*i"] {
            let expected = await resolver.evaluate(EvaluationInput(source))
            let polar = await resolver.view(FormRequest(.polar), of: await resolver.evaluate(EvaluationInput(source, math: authored)))
            #expect(polar.rowForms == complexRow)
            #expect(polar.selected == .polar && polar.metadata.retainedFidelity == .exact && polar.view?.displayFidelity == .exact)
            if source == "3+4i" {
                #expect(polar.view?.text == (authoredDegrees ? "5∠(180 · atan2(4, 3)/π)°" : "5∠atan2(4, 3)"))
                #expect(polar.view?.copyText == "5*exp(i*atan2rad(4, 3))")
            }
            for style: ExactCopy in [.plain, .unicode] {
                let copy = try #require(polar.copyText(style: style))
                for replayDegrees in [false, true] {
                    var replay = MathOptions()
                    replay.degrees = replayDegrees
                    let restored = await resolver.evaluate(EvaluationInput(copy, math: replay))
                    #expect(restored.metadata.retainedFidelity == .exact, Comment(rawValue: copy))
                    #expect(restored.view?.text == expected.view?.text, Comment(rawValue: copy))
                }
            }
        }
        let radians = await resolver.evaluate(EvaluationInput("atan2rad(1,-1) == 3*pi/4", math: authored))
        #expect(radians.view?.text == "true")
        let origin = await resolver.evaluate(EvaluationInput("exp(i*atan2rad(0,0))", math: authored))
        #expect(origin.status.validity == .undefined)
        let symbolic = await resolver.evaluate(EvaluationInput("exp(i*atan2rad(x,3))", math: authored))
        #expect(symbolic.view?.copyText?.contains("atan2rad") == true)
        #expect(symbolic.view?.copyText?.contains("sangiRadianDirection") == false)
    }
}


@Test func selectingComplexFormsOnlyFormatsTheRetainedValue() async throws {
    let operations = Mutex<[Engine.NativeOperation]>([])
    let resolver = Resolver(engine: Engine(observeNative: { job in operations.withLock { $0.append(job) } }))
    let base = await resolver.evaluate(EvaluationInput("-1-i"))
    let value = try #require(base.value)
    #expect(base.rowForms == complexRow)
    #expect(operations.withLock { $0 } == [.evaluate])

    let polar = await resolver.view(FormRequest(.polar), of: base)
    let exponential = await resolver.view(FormRequest(.exponential), of: polar)
    let rectangular = await resolver.view(FormRequest(.rectangular), of: exponential)
    #expect(polar.value === value && exponential.value === value && rectangular.value === value)
    #expect(rectangular.view?.text == base.view?.text && rectangular.view?.tree == base.view?.tree)
    #expect(operations.withLock { $0 } == [.evaluate, .format, .format])
}

@Test func realScalePreservesComplexComponentsAndRadianCopy() async {
    let resolver = Resolver()
    for degrees in [false, true] {
        var math = MathOptions()
        math.degrees = degrees
        let hinted = await resolver.evaluate(EvaluationInput("e^ipi", math: math))
        #expect(hinted.metadata.kind == .complex && hinted.selected == .rectangular)
        #expect(hinted.rowForms == complexRow)
        #expect(hinted.view?.displayFidelity == .exact)
        #expect(hinted.view?.text == "π ⋅ cos(1) + π ⋅ sin(1)i")
        #expect(hinted.view?.copyText == "pi*cos(1*rad) + pi*sin(1*rad)*i")
        #expect(hinted.status.info?.message == "Read as (e^i)π")
        let negative = await resolver.evaluate(EvaluationInput("(-2*pi)*exp(-i)", math: math))
        #expect(negative.view?.copyText == "-2*pi*cos(1*rad) + 2*pi*sin(1*rad)*i")
        #expect(negative.view?.displayFidelity == .exact)
    }
}

@Test func trigSimplificationCarriesPoles() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for (degrees, angleAtPole, nonPole) in [(false, "pi/2", "0"), (true, "90", "30")] {
        var math = MathOptions()
        math.degrees = degrees
        let result = await resolver.evaluate(EvaluationInput("simplify(tan(x)*cos(x))", math: math))
        #expect(result.view?.text == "sin(x)")
        let guardCondition = try #require(result.metadata.conditions.first)
        #expect(result.view?.visibleConditions == [guardCondition])
        #expect(guardCondition.predicate.kind == .nonzero)
        #expect(result.metadata.conditions.count == 1)
        #expect(result.status.info == nil)
        if !degrees {
            #expect(result.view?.copyText == "sin(x)  (cos(x) ≠ 0)")
        }

        let latex = await resolver.view(FormRequest(.latex), of: result)
        #expect(latex.view?.visibleConditions == [guardCondition])
        let retained = try #require(result.value)
        let replay = await engine.evaluate("replace(ans,x,\(angleAtPole))",
                                           bindings: ["ans": retained], canonical: true, math: math)
        #expect(replay.nativeStatus == QALC_STATUS_UNDEFINED)
        let defined = await engine.evaluate("replace(ans,x,\(nonPole))",
                                            bindings: ["ans": retained], canonical: true, math: math)
        #expect(defined.text == (degrees ? "1 ∕ 2" : "0"))
        #expect(defined.conditions.isEmpty)

        let nested = await resolver.evaluate(EvaluationInput("replace(simplify(tan(x)*cos(x)),x,\(angleAtPole))", math: math))
        #expect(nested.status.validity == .undefined)
        let identity = await resolver.evaluate(EvaluationInput("sin(2*x)^2+cos(2*x)^2 as simplified", math: math))
        #expect(identity.view?.text == "1")
        #expect(identity.metadata.conditions.isEmpty)
    }
    let quotient = await resolver.evaluate(EvaluationInput("simplify(x/x)"))
    #expect(quotient.view?.copyText == "1  (x ≠ 0)")
    let fractional = await resolver.evaluate(EvaluationInput("simplify(tan(x/3)*cos(x/3))"))
    #expect(fractional.view?.copyText == "sin(x/3)  (cos(x / 3) ≠ 0)")
    let otherSymbol = await resolver.evaluate(EvaluationInput("simplify(tan(t)*cos(t))"))
    #expect(otherSymbol.view?.copyText == "sin('t')  (cos('t') ≠ 0)")
    let named = await resolver.evaluate(EvaluationInput("simplify(tan(why)*cos(why))"))
    #expect(named.view?.copyText == "sin('why')  (cos('why') ≠ 0)")
    let namedCopy = try #require(named.view?.copyText)
    let namedPaste = await resolver.evaluate(EvaluationInput(namedCopy))
    #expect(namedPaste.metadata.conditions.map(\.predicate) == named.metadata.conditions.map(\.predicate))
    #expect(namedPaste.view?.visibleConditions.map(\.text) == named.view?.visibleConditions.map(\.text))
    let publicPaste = await resolver.evaluate(EvaluationInput("sin(x)  (cos(x) ≠ 0)"))
    #expect(publicPaste.view?.copyText == "sin(x)  (cos(x) ≠ 0)")
    for (angle, pole) in [("x*deg", "90"), ("x*turn", "1/4"), ("x*gon", "100"), ("x", "90*deg"),
                           ("x", "(pi/2)*rad"), ("x", "pi/2+y-y")] {
        let result = await resolver.evaluate(EvaluationInput("replace(simplify(tan(\(angle))*cos(\(angle))),x,\(pole))"))
        #expect(result.status.validity == .undefined, Comment(rawValue: "\(angle), \(pole)"))
    }
    let lazy = await resolver.evaluate(EvaluationInput("if(0,simplify(tan(x)*cos(x)),5)"))
    #expect(lazy.view?.text == "5" && lazy.metadata.conditions.isEmpty)
    let twice = await resolver.evaluate(EvaluationInput("replace(replace(simplify(tan(x)*cos(x)),x,y),y,90*deg)"))
    #expect(twice.status.validity == .undefined)
}

@Test func radicalCanonicalizationRetainsExactValue() async throws {
    let resolver = Resolver()
    for (source, shown, copy) in [
        ("1/(1+sqrt(2))", "√(2) − 1", "sqrt(2) - 1"),
        ("sin(pi/12)", "(√(6) − √(2)) ∕ 4", "(sqrt(6) - sqrt(2))/4"),
        ("cos(15 deg)", "(√(6) + √(2)) ∕ 4", "(sqrt(6) + sqrt(2))/4"),
        ("1/(sqrt(2)+sqrt(3))", "√(3) − √(2)", "sqrt(3) - sqrt(2)"),
        ("1/(sqrt(2)-sqrt(3))", "−√(3) − √(2)", "-sqrt(3) - sqrt(2)"),
        ("-1/(sqrt(2)+sqrt(3))", "−√(3) + √(2)", "-sqrt(3) + sqrt(2)"),
        ("rationalize 1/sqrt(2)", "√(2) ∕ 2", "sqrt(2)/2"),
        ("rationalise(1/sqrt(2))", "√(2) ∕ 2", "sqrt(2)/2"),
        ("1/sqrt(2) as rationalized", "√(2) ∕ 2", "sqrt(2)/2"),
        ("1/sqrt(2) rationalised", "√(2) ∕ 2", "sqrt(2)/2"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == shown && result.view?.copyText == copy, Comment(rawValue: source))
        #expect(result.metadata.kind == .exactReal, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact && result.status.info == nil)
        #expect(result.rowForms == [.exact, .decimal, .latex, .code])
        let decimalRequest = FormRequest(.decimal, parameter: .places(8))
        let decimal = await resolver.view(decimalRequest, of: result)
        #expect(decimal.view?.displayFidelity == .rounded)
        let reparsed = await resolver.evaluate(EvaluationInput(copy, request: decimalRequest))
        #expect(decimal.view?.text == reparsed.view?.text, Comment(rawValue: source))
        let exact = await resolver.view(FormRequest(.exact), of: decimal)
        #expect(exact.view?.text == shown && exact.value === result.value)
    }
}

@Test func symbolicLogHasNoApproximateCoefficient() async {
    let resolver = Resolver()
    for (source, shown, copied) in [
        ("log(x*y)", "log(xy)", "log(x*y)"),
        ("log(x*y,3)", "log(xy, 3)", "log(x*y, 3)"),
        ("ln(x*y)", "ln(xy)", "ln(x*y)"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == shown && result.view?.copyText == copied)
        #expect(result.metadata.retainedFidelity == .exact && result.view?.displayFidelity == .exact)
        #expect(!result.rowForms.contains(.decimal))
    }
}

@Test func principalBranchesNeverWidenOnGuardedRewrite() async {
    let resolver = Resolver()
    for (source, copied) in [
        ("simplify(exp(ln(x)))", "exp(ln(x))"),
        ("simplify(sqrt(x^2))", "sqrt(x^2)"),
        ("simplify(tan(x*deg)*cos(x*rad))", "tan(x*deg)*cos(x*rad)"),
        ("rationalise 1/(x+sqrt(2))", "1/(x + sqrt(2))"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == copied, Comment(rawValue: source))
        #expect(result.status.info?.code == "no-supported-rewrite")
        #expect(result.view?.visibleConditions.isEmpty == true)
    }
    let composed = await resolver.evaluate(EvaluationInput("simplify(tan(ln(x))*cos(ln(x)))"))
    #expect(composed.view?.copyText == "tan(ln(x))*cos(ln(x))")
    #expect(composed.status.info?.code == "no-supported-rewrite")
    for verb in ["simplify", "rationalize", "rationalise"] {
        let nested = await resolver.evaluate(EvaluationInput("1+\(verb)(ln(exp(x)))"))
        #expect(nested.view?.copyText == "1 + ln(exp(x))")
    }
    let numeric = await resolver.evaluate(EvaluationInput("1+replace(simplify(ln(exp(x))),x,4*i)"))
    #expect(numeric.view?.copyText == "1 + (4 - 2*pi)*i")
    for source in ["simplify(log(x,x-x+1))", "simplify(tan(x)*cos(x)+1/0)", "simplify(tan(x/0)*cos(x/0))",
                   "simplify(tan(pi/2)*cos(pi/2))", "simplify(tan(-90°)*cos(-90°))"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .undefined, Comment(rawValue: source))
    }
    let defined = await resolver.evaluate(EvaluationInput("simplify(tan(pi/6)*cos(pi/6))"))
    #expect(defined.view?.copyText == "1/2" && defined.status.info == nil)
}

@Test func unsupportedSimplifyKeepsInputAndSaysSo() async {
    let resolver = Resolver()
    for source in ["simplify(x+1)", "simplify x+1", "x+1 simplified", "x+1 as simplified", "x+1 as simplest"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == "x + 1" && result.view?.copyText == "x + 1")
        #expect(result.status.validity == .valid && result.status.request == .completed)
        #expect(result.status.info?.code == "no-supported-rewrite")
        #expect(result.status.info?.message == "No supported rewrite found")
    }
    let leading = await resolver.evaluate(EvaluationInput("simplest sin(x)^2+cos(x)^2"))
    #expect(leading.view?.text == "1" && leading.status.info == nil)
}
