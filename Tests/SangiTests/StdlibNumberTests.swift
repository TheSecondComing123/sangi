import Foundation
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
        ("0.1+0.2=0.3", .boolean, .canonical),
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
    let fallback = await resolver.evaluate(EvaluationInput("0.2", request: FormRequest(.hex)))
    #expect(fallback.selected == .fraction && fallback.selectedBy == .fallback && fallback.view?.copyText == "1/5")
}

@Test func shortRationalDefaultHasDefinedBoundary() async {
    let resolver = Resolver()
    let cases: [(String, FormID, SelectionRule, String)] = [
        ("mean([998/999,998/999])", .exact, .canonical, "998/999"),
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
        ("min(0.5,1e0)", .fraction), ("1 + (2^(0.5+0.5))", .exact),
        ("2^+2e0", .exact), ("2^(-1.0)", .fraction), ("2^2.0^1.0", .exact), ("2^√.25", .exact),
    ]
    for (source, form) in canonical {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == form && result.selectedBy == .canonical, Comment(rawValue: source))
    }
    for source in ["0.1 to percent", "1e-1 to percent"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .percent && result.selectedBy == .explicit && result.view?.copyText == "10%")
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

@Test func fixedAndSigFigCarryAcrossThreshold() async {
    let resolver = Resolver()
    let cases = [
        ("9.995 to 2 dp", "≈ 10.00"),
        ("-9.995 to 2 dp", "≈ −10.00"),
        ("999999.9 to 0 dp", "≈ 1000000"),
        ("999999.9 to 6 sf", "≈ 1 × 10⁶"),
        ("1000000 to 6 sf", "1 × 10⁶"),
        ("0.00099999999 to 3 sf", "≈ 0.001"),
        ("0.00099949 to 3 sf", "≈ 9.99 × 10⁻⁴"),
        ("0 to 3 sf", "0"),
        ("0 to 2 dp", "0.00"),
        ("0 as engineering", "0"),
        ("0 as scientific", "0"),
        ("999.99999999999999 as engineering", "≈ 1 × 10³"),
        ("-0.000042 as eng", "−42 × 10⁻⁶"),
    ]
    for (source, answer) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == answer, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact, Comment(rawValue: source))
    }
}

@Test @MainActor func precisionSettingKeepsAnsButRoundChangesIt() async throws {
    let operations = Mutex<[Engine.NativeOperation]>([])
    let resolver = Resolver(engine: Engine(observeNative: { job in operations.withLock { $0.append(job) } }))
    let base = await resolver.evaluate(EvaluationInput("1/7"))
    let decimal = await resolver.view(FormRequest(.decimal, parameter: .places(2)), of: base)
    #expect(decimal.view?.copyText == "0.14" && decimal.value === base.value)
    #expect(operations.withLock { $0 } == [.evaluate, .format])

    let model = barWithTestEditor()
    model.input = "1/7 to 2 dp"
    await model.waitForEvaluation()
    #expect(model.copyText == "0.14" && model.slot == "2 dp")
    #expect(model.spokenAnswer.contains("rounded to 2 decimal places"))
    model.select(.fraction)
    await model.waitForEvaluation()
    #expect(model.copyText == "1/7" && model.slot == nil)
    model.select(.decimal)
    await model.waitForEvaluation()
    #expect(model.copyText == "0.14" && model.slot == "2 dp")
    model.submit()
    model.input = "ans*7"
    await model.waitForEvaluation()
    #expect(model.copyText == "1")

    model.input = "round(1/7,2)"
    await model.waitForEvaluation()
    #expect(model.copyText == "7/50")
    model.submit()
    model.input = "ans*7"
    await model.waitForEvaluation()
    #expect(model.copyText == "49/50")

    model.input = "a = 1/7 to 2 dp"
    await model.waitForEvaluation()
    #expect(model.slot == "↩ sets a  ·  2 dp")
    #expect(model.spokenAnswer.contains("Return sets a"))
}

@Test @MainActor func mixedNumberSignAndRoundTrip() async throws {
    let resolver = Resolver()
    for (source, copy) in [("11/8 as mixed", "1 3/8"), ("-11/8 as mixed", "-1 3/8")] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == copy)
        #expect(result.rowForms == [.fraction, .mixed, .decimal, .latex, .code])
        let tree = try #require(result.view?.tree)
        guard case .mixed = tree else { Issue.record("Missing mixed-number tree"); continue }
        #expect(tree.spoken.contains("and"))
        let reparsed = await resolver.evaluate(EvaluationInput(copy))
        #expect(reparsed.view?.copyText == (copy.hasPrefix("-") ? "-11/8" : "11/8"))
    }
    for source in ["3/8 as mixed", "2 as mixed", "sqrt(2) as mixed", "≈ 1.375 as mixed"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(!result.rowForms.contains(.mixed) && result.status.info?.code == "form-not-applicable")
    }
    for source in ["11/8 in mixed numbers", "min(11/8,2) as mixed", "(2 m/1 m)*(11/16) as mixed"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == "1 3/8", Comment(rawValue: source))
    }
}

@Test @MainActor func dpShowsTrailingZerosAndSuggestsScientificForRoundedZero() async {
    let model = BarModel()
    model.input = "≈ 0.00042 to 2 dp"
    await model.waitForEvaluation()
    #expect(model.answer == "0.00" && model.approximate)
    #expect(model.slot == "2 dp  ·  rounded to zero")
    #expect(model.moreForms.contains(.scientific))
    model.select(.scientific)
    await model.waitForEvaluation()
    #expect(model.shownForm == .scientific && model.answer.contains("E−4"))
    model.input = "0 to 2 dp"
    await model.waitForEvaluation()
    #expect(model.answer == "0.00" && !model.approximate && model.slot == "2 dp")
    #expect(!model.moreForms.contains(.scientific))
}

@Test func roundTiesAwayFromZeroByDefault() async {
    let resolver = Resolver()
    let cases = [
        ("round(2.5)", "3"), ("round(-2.5)", "-3"),
        ("round(2.675,2)", "2.68"), ("round(-2.675,2)", "−2.68"),
        ("round(2.5,0,1)", "2"), ("round(-2.5,0,1)", "-2"),
        ("round(3.5,0,1)", "4"), ("round(-3.5,0,1)", "-4"),
        ("round -35 to nearest 10", "-40"),
        ("round 1.25 to nearest 0.5", "3/2"),
        ("round 2.675 to 2 decimal places", "2.68"),
        ("round 2.5 to even", "2"),
        ("round(0.12345678901234,12)", "0.123456789012"),
    ]
    for (source, copy) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == copy, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact && result.status.successful, Comment(rawValue: source))
    }
    let composed = await resolver.evaluate(EvaluationInput("round 37 to nearest 10 to nearest 100"))
    let exact = await resolver.view(FormRequest(.exact), of: composed)
    #expect(composed.view?.copyText == "0" && exact.view?.copyText == "40")
    for source in ["round 37 to nearest 10 to cm", "round (3+4i) to nearest 1"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(!result.status.successful, Comment(rawValue: source))
    }
}

@Test func precisionArgumentsValidated() async {
    let resolver = Resolver()
    for clause in ["-1 dp", "1.5 dp", "31 dp", "0 sf", "-1 sig fig", "nearest 0", "nearest -5",
                   "nearest inf", "nearest 1/0", "nearest 1e1001", "nearest NaN"] {
        let result = await resolver.evaluate(EvaluationInput("7 to \(clause)"))
        #expect(result.status.info?.code == "invalid-precision", Comment(rawValue: clause))
        #expect(!result.status.successful && result.view?.copyText == "7")
    }
    for (clause, copy) in [("2 dp", "0.14"), ("2 decimal places", "0.14"), ("2 sf", "0.14"),
                           ("2 sig figs", "0.14"), ("2 digits", "0.14"), ("nearest 0.1", "0.1")] {
        for connector in ["as", "in", "to", "into", "→"] {
            let source = "1/7 \(connector) \(clause)"
            let result = await resolver.evaluate(EvaluationInput(source))
            #expect(result.status.successful && result.view?.copyText == copy, Comment(rawValue: source))
        }
    }
    let inch = await resolver.evaluate(EvaluationInput("5 in to cm"))
    #expect(inch.view?.copyText == "12.7 cm" && inch.status.successful)
    let noConnector = await resolver.evaluate(EvaluationInput("1/7 2 digits"))
    #expect(noConnector.requested == nil)
    let signedStep = await resolver.evaluate(EvaluationInput("0.2 to nearest +.2"))
    #expect(signedStep.status.successful && signedStep.view?.copyText == "0.2")
    let pi = await resolver.evaluate(EvaluationInput("pi to 30 dp"))
    #expect(pi.view?.copyText == "3.141592653589793238462643383280")
    let quantity = await resolver.evaluate(EvaluationInput("5 m to cm to 2 dp"))
    #expect(quantity.view?.copyText == "500.00 cm" && quantity.view?.displayFidelity == .exact)
    let insufficient = await resolver.evaluate(EvaluationInput("sin(1) to 30 digits"))
    #expect(insufficient.status.info?.code == "form-not-applicable" && insufficient.view?.copyText == "≈ 0.84147098")
    let preferences = await resolver.evaluate(EvaluationInput("1/7 rounded", math: {
        var math = MathOptions()
        math.decimalPlaces = 3
        return math
    }()))
    #expect(preferences.view?.copyText == "0.143" && preferences.requested?.parameter == .places(3))
}

@Test func radixRoundTripsForTerminatingFractions() async throws {
    let resolver = Resolver()
    let cases: [(String, FormID, String, String, String)] = [
        ("3/8 as binary", .binary, "0.011₂", "0b0.011", "3 ∕ 8"),
        ("-5/16 as hex", .hex, "−0.5₁₆", "-0x0.5", "−5 ∕ 16"),
        ("-513/512 as octal", .octal, "−1.001₈", "-0o1.001", "−513 ∕ 512"),
        ("1/16 as oct", .octal, "0.04₈", "0o0.04", "1 ∕ 16"),
        ("3/8 as radix 2", .base, "0.011₂", "0b0.011", "3 ∕ 8"),
        ("24 as duodecimal", .base, "20₁₂", #"base("20", 12)"#, "24"),
        ("-255 to base 36", .base, "−73₃₆", #"base("-73", 36)"#, "−255"),
        ("0x1E5.1 as hex", .hex, "1E5.1₁₆", "0x1E5.1", "7761 ∕ 16"),
    ]
    for (source, form, display, copy, exact) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        let context = Comment(rawValue: source)
        #expect(result.selected == form && result.view?.text == display && result.view?.copyText == copy, context)
        #expect(result.view?.displayFidelity == .exact && result.metadata.retainedFidelity == .exact, context)
        let roundTrip = await resolver.evaluate(EvaluationInput(copy, request: FormRequest(.exact)))
        #expect(roundTrip.view?.text == exact, context)
    }
    let decimal = await resolver.evaluate(EvaluationInput("0B.11"))
    #expect(decimal.selected == .decimal && decimal.view?.text == "0.75")
    let fraction = await resolver.view(FormRequest(.fraction), of: decimal)
    #expect(fraction.value === decimal.value && fraction.view?.text == "3 ∕ 4")
    #expect(decimal.completionForms.contains(.binary))
    let quoted = await resolver.evaluate(EvaluationInput(#"base("1E5.1",16)"#))
    #expect(quoted.view?.text == "7761 ∕ 16")
    let equivalent = await resolver.evaluate(EvaluationInput("255 as hex as base 16"))
    #expect(equivalent.status.successful && equivalent.view?.text == "0xFF")
    let throughCLIForm = await resolver.evaluate(EvaluationInput("255 as base 36", request: FormRequest(.base)))
    #expect(throughCLIForm.view?.text == "73₃₆")
    let unicode = await resolver.evaluate(EvaluationInput("3/8 as binary", copyStyle: .unicode))
    #expect(unicode.view?.copyText == "0.011₂")
}

@Test func nonterminatingRadixKeepsFraction() async {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for (source, base) in [("1/3 as binary", 2), ("1/3 to oct", 8), ("1/3 in hex", 16), ("1/3 in base 16", 16)] {
        let result = await resolver.evaluate(EvaluationInput(source))
        let context = Comment(rawValue: source)
        #expect(result.status.info?.code == "form-not-applicable", context)
        #expect(result.status.info?.message == "No terminating base-\(base) representation", context)
        #expect(result.status.validity == .valid && result.selected == .fraction && result.selectedBy == .fallback, context)
        #expect(result.view?.text == "1 ∕ 3" && result.view?.copyText == "1/3", context)
        #expect(result.value != nil && result.namedForms == [.continuedFraction] && !result.completionForms.contains(.binary), context)
    }
    let ternary = await resolver.evaluate(EvaluationInput("1/2 as base 3"))
    #expect(ternary.selected == .fraction && ternary.status.info?.message == "No terminating base-3 representation")
    let tooLarge = await resolver.evaluate(EvaluationInput("1/2^20000 as binary"))
    #expect(tooLarge.selected == .fraction && tooLarge.status.info?.message == "Radix fraction is too large to display")
}

@Test func invalidDigitsNeverReachQalc() async {
    let calls = Mutex(0)
    let resolver = Resolver(engine: Engine(observeNative: { _ in calls.withLock { $0 += 1 } }))
    let invalid = [
        "0b2", "0b1.2", "0o8", "0xFG", "0x", "0x1_00", "0b1.1.1", "0b1_00",
        #"base("ZZ",16)"#, #"base("ZZ",16"#, #"base("73",37)"#,
        "hex(FG,0)", "hex(FG,0,0)", "bin(102,1)", "oct(8,0)", "base 21 2",
        "1 + hex(GG)", "base(     " + String(repeating: "base(", count: 4_000),
    ]
    for source in invalid {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil,
                Comment(rawValue: String(source.prefix(60))))
    }
    #expect(calls.withLock { $0 } == 0)
    #expect(Reading("0b1.2").diagnostic?.range == NSRange(location: 4, length: 1))
}

@Test func signedBitOperationsAndWidthGuard() async {
    let resolver = Resolver()
    let cases = [
        ("5&3", "1"), ("5|3", "7"), ("5 xor 3", "6"), ("5 ⊕ 3", "6"),
        ("-5 & 3", "3"), ("-5 | 3", "−5"), ("-5 xor 3", "−8"),
        ("~0", "−1"), ("~-5", "4"), ("3<<4", "48"), ("-5 >> 1", "−3"),
        ("shift(-5,-1)", "−3"), ("popcount(255)", "8"),
        ("clz(12,8)", "4"), ("ctz(12,8)", "2"), ("clz(0,8)", "8"), ("ctz(0,8)", "8"),
        ("bitcmp(5,4)", "10"), ("bitcmp(15,4)", "0"), ("bitcmp(-8,4)", "7"),
        ("bitcmp(5)", "250"), ("bitcmp(5,4,1)", "−6"),
    ]
    for (source, expected) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.successful && result.view?.text == expected, Comment(rawValue: source))
        let forms: [FormID] = ["0", "1", "−1"].contains(expected) ? [.exact, .latex] : [.exact, .hex, .binary, .factored]
        #expect(result.rowForms == forms, Comment(rawValue: source))
    }
    for source in ["bitcmp(16,4)", "bitcmp(-9,4)", "2+bitcmp(2^4,4)", "0*bitcmp(16,4)", "1 << 2000001",
                   "popcount(-1)", "0*(1.5&2)", "1.5|2", "~1.5"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
}

@Test @MainActor func radixMoreAndRichPasteRetainSelectedView() async throws {
    let model = BarModel()
    model.input = "3/8 as binary"
    await model.waitForEvaluation()
    #expect(model.shownForm == .binary && model.copyText == "0b0.011")
    model.select(.fraction)
    await model.waitForEvaluation()
    #expect(model.moreForms == [.binary, .continuedFraction])
    model.select(.binary)
    await model.waitForEvaluation()
    #expect(model.copyText == "0b0.011")

    model.input = "1/3 as binary"
    await model.waitForEvaluation()
    model.select(.decimal)
    await model.waitForEvaluation()
    #expect(model.moreForms == [.continuedFraction])

    let resolver = Resolver()
    let resolution = await resolver.evaluate(EvaluationInput("255"))
    let snapshot = try #require(resolution.value?.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .exact,
        interpretation: .init(expression: "255", degrees: false, caretIsXOR: false), form: .base, radix: 36)
    let item = ResultClipboard(text: #"base("73", 36)"#, payload: payload)
    let replacement = try #require(model.prepareResultPaste(item))
    model.input = replacement
    await model.waitForEvaluation()
    #expect(model.shownForm == .base && model.moreTitle == "Base 36")
    #expect(model.copyText == #"base("73", 36)"#)
}
