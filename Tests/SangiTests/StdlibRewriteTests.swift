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
            let approximate = await resolver.evaluate(EvaluationInput("3+4i", request: FormRequest(form), math: authored))
            #expect(approximate.view?.displayFidelity == .rounded)
            #expect(approximate.metadata.retainedFidelity == .exact)
            let roundedCopy = try #require(approximate.view?.copyText)
            // Rotation can move a component by at most radius × angular error.
            let halfLastUnit = form == .polar && authoredDegrees ? 0.005 * Double.pi / 180 : 0.00005
            for replayDegrees in [false, true] {
                var replay = MathOptions()
                replay.degrees = replayDegrees
                let restored = await resolver.evaluate(EvaluationInput(copy, math: replay))
                #expect(restored.metadata.retainedFidelity == .exact)
                #expect(restored.view?.text == "−1 − i")
                for (function, expected) in [("re", 3.0), ("im", 4.0)] {
                    let component = await engine.evaluate("\(function)(\(roundedCopy))", form: .decimal, math: replay)
                    let actual = try #require(Double(component.text.replacingOccurrences(of: "−", with: "-")))
                    #expect(abs(actual - expected) <= 5 * halfLastUnit)
                }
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
    for (copy, answer, notation) in [
        ("5*(cos(53.13*deg)+i*sin(53.13*deg))", "≈ 5∠53.13°", degrees),
        ("5*(cos(0.9273*rad)+i*sin(0.9273*rad))", "≈ 5∠0.9273", MathOptions()),
    ] {
        let result = await resolver.evaluate(EvaluationInput("3+4i as polar", math: notation))
        #expect(result.view?.text == answer && result.view?.copyText == copy)
    }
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
    #expect(nearSpecial.view?.displayFidelity == .rounded)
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
        for source in ["-1-1e-10*i as polar", "-1+1e-10*i as polar"] {
            let result = await resolver.evaluate(EvaluationInput(source, math: math))
            guard case .complexPhase(_, .number(let number), _) = result.view?.tree else {
                Issue.record("Expected a numeric phase for \(source)")
                continue
            }
            let phase = try #require(Double(number.replacingOccurrences(of: "−", with: "-")))
            let bound = degrees ? 180 : Double.pi
            #expect(phase > -bound && phase <= bound)
            #expect((phase < 0) == source.hasPrefix("-1-"))
        }
    }
    let infinite = await resolver.evaluate(EvaluationInput("inf*i"))
    #expect(!infinite.rowForms.contains(.polar) && !infinite.rowForms.contains(.exponential))
    let rounded = await resolver.evaluate(EvaluationInput("ln(-2) as exact"))
    #expect(rounded.status.info?.code == "form-not-applicable")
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
