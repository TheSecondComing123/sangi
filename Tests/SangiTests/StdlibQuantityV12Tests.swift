import Foundation
import Testing
@testable import Sangi

@Test func dmsCarriesMinutesAndSecondsWithOneSign() async throws {
    let resolver = Resolver()
    for (source, answer, fidelity) in [
        ("12.5 deg", "12° 30′", Fidelity.exact),
        ("-(12 deg + 34 arcmin + 56 arcsec)", "−12° 34′ 56″", .exact),
        ("-0.5 arcsec", "≈ −0° 1″", .rounded),
        ("-0.49 arcsec", "≈ 0°", .rounded),
        ("12 deg + 34 arcmin + 59.5 arcsec", "≈ 12° 35′", .rounded),
        ("12.99999999 deg", "≈ 13°", .rounded),
        ("(pi/6) rad", "30°", .exact),
        ("1 rad", "≈ 57° 17′ 45″", .rounded),
        ("1 arcmin", "0° 1′", .exact),
    ] {
        let dms = await resolver.evaluate(EvaluationInput(source, request: FormRequest(.dms)))
        #expect(dms.view?.text == answer, Comment(rawValue: source))
        #expect(dms.view?.displayFidelity == fidelity)
        #expect(dms.metadata.retainedFidelity == .exact)
    }

    let negative = await resolver.evaluate(EvaluationInput("-12.5 deg as DMS"))
    let literal = try #require(negative.view?.copyText)
    #expect(literal == "-(12° + 30 arcmin)")
    var degrees = MathOptions()
    degrees.degrees = true
    let copied = await resolver.evaluate(EvaluationInput(literal + " to deg", math: degrees))
    #expect(copied.view?.text == "−12.5°")
    let implied = await resolver.evaluate(EvaluationInput("12.5 as DMS", math: degrees))
    #expect(implied.view?.text == "12° 30′")
    #expect(implied.slot == "Read as degrees")
    let carried = await resolver.evaluate(EvaluationInput("12.99999999 deg as DMS"))
    #expect(carried.view?.copyText == "≈ 13°")
    let exact = await resolver.view(FormRequest(.exact), of: carried)
    #expect(exact.view?.text == "(1299999999 ∕ 100000000) °")
    let ambiguous = await resolver.evaluate(EvaluationInput("uncertainty(12, 0.5, 0) deg as DMS"))
    #expect(ambiguous.status.info?.code == "form-not-applicable")
    #expect(ambiguous.selected != .dms)
}

@Test func mixedUnitsStayInSameDimension() async throws {
    let resolver = Resolver()
    for (source, answer, copy) in [
        ("5.25 ft as ft and in", "5 ft 3 in", "5 ft + 3 in"),
        ("-5.25 ft in feet and inches", "−5 ft 3 in", "-(5 ft + 3 in)"),
        ("90 min to h as h and min", "1 h 30 min", "1 h + 30 min"),
        ("3661 s as hours minutes seconds", "1 h 1 min 1 s", "1 h + 1 min + 1 s"),
        ("3661 s as h and min", "1 h 61 ∕ 60 min", "1 h + 61/60 min"),
        ("1.5 lb as lb and oz", "1 lb 8 oz", "1 lb + 8 oz"),
    ] {
        let value = await resolver.evaluate(EvaluationInput(source))
        #expect(value.status.successful, Comment(rawValue: source))
        #expect(value.view?.text == answer, Comment(rawValue: source))
        #expect(value.view?.copyText == copy)
        #expect(value.view?.displayFidelity == .exact)
        #expect(value.rowForms.contains(.mixedUnits))
        let exact = await resolver.view(FormRequest(.exact), of: value)
        #expect(exact.rowForms.contains(.mixedUnits))
        #expect(exact.view != nil)
    }
    for source in ["1 h as ft and in", "1 m^2 as ft and in", "20 °C as mixed units", "sin(1) m as mixed units"] {
        let value = await resolver.evaluate(EvaluationInput(source))
        #expect(value.status.info?.code == "form-not-applicable", Comment(rawValue: source))
        #expect(!value.rowForms.contains(.mixedUnits))
        #expect(value.view != nil)
    }
    let conflict = await resolver.evaluate(EvaluationInput("5 ft as ft and in as h and min"))
    #expect(conflict.status.info?.message == "Pick one: ft and in or h and min")
    #expect(conflict.status.info?.action == "Keep h and min")
    let chain = await resolver.evaluate(EvaluationInput("5.25 ft as ft and in to cm"))
    #expect(chain.view == nil)
    let legacy = await resolver.evaluate(EvaluationInput("38 in to ft"))
    #expect(legacy.view?.text == "3 ft + 2 in")
}

@Test func measuredConstantsKeepUncertaintyAndSource() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let source = "gravitational constant"
    let value = await resolver.evaluate(EvaluationInput(source))
    let measurement = try #require(value.measurement)
    #expect(measurement.version == "CODATA 2022")
    #expect(measurement.source?.host() == "physics.nist.gov")
    let old = MeasurementEstimate(id: "2018-gravitation", uncertainty: measurement.uncertainty, copy: measurement.copy)
    #expect(old.source == nil && old.version == nil)
    #expect(value.selected == .decimal && value.rowForms == [.decimal])
    #expect(value.slot == "± 1.5E−15")
    #expect(value.metadata.retainedFidelity == .estimate)
    #expect(value.view?.displayFidelity == .estimate)
    #expect(value.view?.text == "6.67430E−11 m³ ∕ (kg⋅s²)")

    var xor = MathOptions()
    xor.caretIsXOR = true
    let converted = await resolver.evaluate(EvaluationInput("newtonian constant of gravitation to cm**3/(g*s**2)", math: xor))
    #expect(converted.view?.text == "6.67430E−8 cm³ ∕ (g⋅s²)")
    #expect(converted.slot == "± 1.5E−12")
    #expect(converted.measurement?.source == measurement.source)

    let copied = try #require(value.view?.copyText)
    let publicPaste = await resolver.evaluate(EvaluationInput(copied, math: xor))
    #expect(publicPaste.metadata.kind == .quantity)
    #expect(publicPaste.metadata.retainedFidelity != .exact)
    let retained = try #require(value.value)
    let snapshot = try #require(retained.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .estimate,
        interpretation: .init(expression: copied, degrees: false, caretIsXOR: true), form: .decimal)
    let replay = await engine.replay(payload)
    #expect(replay?.note == value.slot)
    #expect(replay?.native?.measurement?.source == measurement.source)
    let binding = await engine.evaluate("ans", bindings: ["ans": retained], captureValue: true, canonical: true)
    #expect(binding.native?.measurement?.source == measurement.source)
    let ratio = await resolver.evaluate(EvaluationInput("gravitational constant / gravitational constant"))
    #expect(ratio.metadata.kind == .exactReal && ratio.metadata.retainedFidelity != .exact)
    let alpha = await resolver.evaluate(EvaluationInput("fine structure constant"))
    #expect(alpha.view?.text == "0.0072973525643")
    #expect(alpha.slot == "± 1.1E−12")
    #expect(alpha.selected == .decimal)
    let precision = await resolver.evaluate(EvaluationInput(source + " to 2 dp"))
    #expect(precision.status.info?.code == "form-not-applicable")
    #expect(precision.view?.displayFidelity == .estimate)
    let incompatible = await resolver.evaluate(EvaluationInput(source + " to m"))
    #expect(incompatible.status.validity == .invalidInput)
}
