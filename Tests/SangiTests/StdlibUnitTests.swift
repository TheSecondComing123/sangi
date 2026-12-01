import Foundation
import Testing
@testable import Sangi

@Test func affineTemperatureKeepsDeltaAndFix() async throws {
    let resolver = Resolver()
    let source = "(30 °C - 68 °F) to °F"
    let resolution = await resolver.evaluate(EvaluationInput(source))
    #expect(resolution.status.info?.code == "delta-target")
    #expect(resolution.status.info?.action == "Change to Δ°F")
    #expect(resolution.view?.copyText == "10 Δ°C")
    let engine = Engine()
    let warning = await engine.evaluate("gap = \(source)", previewAssignment: true, canonical: true)
    let fix = try #require(warning.diagnostic?.fix)
    var fixed = "gap = \(source)"
    fixed.replaceSubrange(try #require(Range(fix.range, in: fixed)), with: fix.replacement)
    #expect(fixed == "gap = (30 °C - 68 °F) to Δ°F")
    let answer = await engine.evaluate(fixed, previewAssignment: true, canonical: true)
    #expect(answer.text == "18 Δ°F")

    for (source, expected) in [
        ("(30 °C - 20 °C) to Δ°F", "18 Δ°F"), ("(30 °C - 68 °F) to Δ°F", "18 Δ°F"),
        ("(68 °F - 30 °C) to Δ°C", "-10 Δ°C"), ("20 °C + 18 Δ°F", "30°C"),
        ("20 °C - 18 Δ°F", "10°C"), ("18 Δ°F + 20 °C", "30°C"),
        ("310 K - 300 K", "10 Δ°C"), ("20 °C - 20 °C", "0 Δ°C"),
        ("20 °C to mK", "293150 mK"), ("300000 mK - 290 K", "10 Δ°C"),
        ("(2*(30 °C - 20 °C)) to Δ°F", "36 Δ°F"), ("10 Δ°C/2 to Δ°F", "9 Δ°F"),
        ("abs(-10 Δ°C) to Δ°F", "18 Δ°F"),
        ("-10 °C - -20 °C", "10 Δ°C"), ("-40 °C to °F", "-40°F")
    ] {
        let value = await resolver.evaluate(EvaluationInput(source))
        #expect(value.view?.copyText == expected, Comment(rawValue: source))
        #expect(value.metadata.retainedFidelity == .exact)
    }

    for source in ["20 °C + 30 °C", "20 °C + -10 °C", "20 °C + (-(10 °C))", "20 °C + 10 K", "20 °C to Δ°F",
                   "10 Δ°C - 20 °C", "20 °C * 10 °C", "2 * (20 °C + 30 °C)"] {
        let value = await resolver.evaluate(EvaluationInput(source))
        #expect(value.status.validity == .invalidInput, Comment(rawValue: source))
        #expect(value.view == nil)
    }
}

@Test func angleCopyRoundTripsAcrossSettings() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for degrees in [false, true] {
        var math = MathOptions()
        math.degrees = degrees
        let authored = await resolver.evaluate(EvaluationInput("90 deg to rad", math: math))
        #expect(authored.metadata.kind == .angle)
        #expect(authored.view?.text == "π ∕ 2 rad")
        let copy = try #require(authored.view?.copyText)
        #expect(copy == "(pi/2) rad")
        #expect(authored.slot == nil)
        math.degrees.toggle()
        let restored = await resolver.evaluate(EvaluationInput(copy + " to deg", math: math))
        #expect(restored.view?.text == "90°")
        #expect(restored.slot == nil)
        let sine = await engine.evaluate("sin(\(copy))", math: math)
        #expect(sine.text == "1")

        let implicit = await resolver.evaluate(EvaluationInput("pi/6 to degrees", math: math))
        #expect(implicit.slot == (math.degrees ? "Read as degrees" : "Read as radians"))
        #expect(implicit.view?.text == (math.degrees ? "≈ 0.523599°" : "30°"))
        #expect(implicit.status.info == nil)
    }
    let zero = await resolver.evaluate(EvaluationInput("0 to turns"))
    #expect(zero.view?.text == "0 turn")
    #expect(zero.metadata.kind == .angle)
    for source in ["0 rad", "(1 rad - 1 rad) to degrees", "sin(0 rad) to degrees", "1 mrad"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .angle, Comment(rawValue: source))
        #expect(result.status.successful)
    }
    let numeric = await resolver.evaluate(EvaluationInput("sin(1) to deg"))
    #expect(numeric.view?.displayFidelity == .rounded)
    #expect(numeric.slot == "Read as radians")
    let inverse = await resolver.evaluate(EvaluationInput("asin(0) to deg"))
    #expect(inverse.view?.text == "0°")
    #expect(inverse.slot == nil)
    let invalid = await resolver.evaluate(EvaluationInput("0 m to degrees"))
    #expect(invalid.status.validity == .invalidInput)
    let simpleTurn = await resolver.evaluate(EvaluationInput("pi/6 to turns"))
    #expect(simpleTurn.view?.copyText == "(1/12) turn")
    let angle = await resolver.evaluate(EvaluationInput("90 deg"))
    let radians = await resolver.view(FormRequest(.radians), of: angle)
    #expect(radians.view?.copyText == "(pi/2) rad")
    #expect(radians.view?.displayFidelity == .exact)
    let turns = await resolver.view(FormRequest(.turns), of: angle)
    #expect(turns.view?.copyText == "(1/4) turn")
}

@Test func measurementPreviewDoesNotLoseExactMagnitude() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    var math = MathOptions()
    math.decimalPlaces = 2
    let preview = await resolver.evaluate(EvaluationInput("100.0 km/h to m/s", math: math))
    #expect(preview.selected == .decimal)
    #expect(preview.selectedBy == .measurement)
    #expect(preview.view?.text == "≈ 27.7778 m/s")
    #expect(preview.view?.displayFidelity == .rounded)
    #expect(preview.metadata.retainedFidelity == .exact)
    let exact = await resolver.view(FormRequest(.exact), of: preview)
    #expect(exact.view?.copyText == "250/9 m/s")
    let value = try #require(preview.value)
    let restored = await engine.evaluate("ans to km/h", bindings: ["ans": value], canonical: true)
    #expect(restored.tree?.exactCopy(.plain) == "100 km/h")
    let terminating = await resolver.evaluate(EvaluationInput("5.0 lb to kg", math: math))
    #expect(terminating.selected == .exact)
    #expect(terminating.view?.text == "2.26796185 kg")
    #expect(terminating.view?.displayFidelity == .exact)
}

@Test func conversionChainPreservesTargetAndExactness() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let chain = await resolver.evaluate(EvaluationInput("5 ft to cm to mm"))
    #expect(chain.view?.text == "1524 mm")
    #expect(chain.view?.copyText == "1524 mm")
    #expect(chain.selected == .exact)
    #expect(chain.metadata.retainedFidelity == .exact)
    let nonterminating = await resolver.evaluate(EvaluationInput("100 km/h to m/s to km/h"))
    #expect(nonterminating.view?.copyText == "100 km/h")
    #expect(nonterminating.selected == .exact)
    let angle = await resolver.evaluate(EvaluationInput("90 deg to rad to turns"))
    #expect(angle.view?.copyText == "(1/4) turn")
    let mixed = await resolver.evaluate(EvaluationInput("38 in to ft"))
    #expect(mixed.view?.copyText == "3 ft + 2 in")
}

@Test func sameDimensionPaceAndDataAreTyped() async {
    let resolver = Resolver()
    for (source, text) in [("5 min/km to km/h", "12 km/h"), ("1 GiB to GB", "1.073741824 GB"),
                           ("8 byte to bits", "64 bits"), ("speed of light in m/s", "299792458 m/s"),
                           ("Planck constant", "6.62607015E−34 J⋅s")] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .quantity, Comment(rawValue: source))
        #expect(result.view?.text == text)
        #expect(result.view?.displayFidelity == .exact)
        #expect(result.status.info == nil)
    }
    let reversed = await resolver.evaluate(EvaluationInput("0.5 Hz to s"))
    #expect(reversed.status.info?.message == "Inverted")
}

@Test func temperatureDeltaUnitSurvivesBinding() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let source = "30 °C - 68 °F"
    let resolution = await resolver.evaluate(EvaluationInput(source))
    let value = try #require(resolution.value)
    let copy = try #require(resolution.view?.copyText)
    #expect(copy == "10 Δ°C")
    #expect(await engine.evaluate("gap to Δ°F", bindings: ["gap": value]).text == "18 Δ°F")
    #expect(await engine.evaluate("20 °C + ans", bindings: ["ans": value]).text == "30 °C")
    #expect(await engine.evaluate("gap to °F", bindings: ["gap": value]).diagnostic?.fix?.replacement == "Δ°F")
    let completion = await Completion.target(source: source, prefix: "Δ").targets(of: resolution, using: engine)
    #expect(completion.rows.map(\.insertion) == ["Δ°C", "Δ°F"])
    #expect(await engine.previewUnit("°F", of: value, math: MathOptions()).isError)
    let payload = ResultClipboard.Payload(v: 1, value: try #require(value.snapshot), conditions: [],
                                          fidelity: .exact, interpretation: .init(expression: source, degrees: false, caretIsXOR: false),
                                          form: .exact)
    let replay = try #require(await engine.replay(payload))
    #expect(replay.text == "10 Δ°C")
    #expect(await engine.evaluate("20 °C + gap", bindings: ["gap": try #require(replay.value)]).text == "30 °C")
    #expect(await engine.evaluate("\(copy) to Δ°F").text == "18 Δ°F")
}
