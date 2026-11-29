import Foundation
import Testing
@testable import Sangi

@Test func answerForms() async {
    let engine = Engine()
    let exact = await engine.evaluate("sqrt(8) + 1/3")
    #expect(exact.tree?.latex == "2\\sqrt{2} + \\frac{1}{3}")
    #expect(exact.tree?.code(.python) == #"2*math.sqrt(2) + __import__("fractions").Fraction(1, 3)"#)
    #expect(await engine.evaluate("1/7 + 1/3", form: .decimal).text == "0.¯476190")
    #expect(await engine.evaluate("sqrt(8) + 1/3", form: .decimal).approximate)
    #expect(await engine.evaluate("360").isInteger)
    let hex = await engine.evaluate("57005", form: .hex)
    #expect(hex.text == "0xDEAD")
    if case .text(let numeral)? = hex.tree {
        #expect(numeral == hex.text)
    } else {
        Issue.record("Hexadecimal digits must not be interpreted as decimal notation")
    }
    #expect(await engine.evaluate("360", form: .binary).text == "1 0110 1000")
    #expect(await engine.evaluate("-360", form: .binary).text == "−1 0110 1000")
    #expect(await engine.evaluate("360 to roman", form: .factors).text == "2³ ⋅ 3² ⋅ 5")
    let decimal = await engine.evaluate("sqrt(8) cm to mm", form: .decimal)
    #expect(decimal.approximate && decimal.text.hasSuffix(" mm"))
}

@Test func messages() async {
    let engine = Engine()
    let open = await engine.evaluate("sqrt(")
    #expect(open.isError)
    let missing = open.message.flatMap { Status.from($0, isError: true) }
    #expect(missing.map { String($0.text.characters) } == "sqrt needs a value")
    #expect(missing?.text.runs.first?.inlinePresentationIntent == .code)
    #expect(await engine.evaluate("1/0").message.flatMap { Status.from($0, isError: false) }?.isError == true)
    let trailing = await engine.evaluate("2+")
    #expect(trailing.text == "2" && !trailing.isError)
    #expect(await engine.evaluate("5 kg + 3 m").isError)
    #expect(await engine.evaluate("5 m to kg").isError)
    let chain = await engine.evaluate("1 kg to g to mg")
    #expect(chain.text == "1000000 mg" && !chain.isError)
    let speed = await engine.evaluate("5 km/h to m/s")
    #expect(!speed.text.isEmpty && !speed.isError)
    #expect(await engine.evaluate("\"a\tb\"").tree != nil)
}

@Test func bigNumbers() async {
    let engine = Engine()
    let factored = await engine.evaluate("factor(360)")
    #expect(factored.text == "2³ ⋅ 3² ⋅ 5")
    let big = await engine.evaluate("2^200")
    #expect(big.isInteger && big.text.count == 61 && big.decimalDigitCount == 61)
    let nondecimal = await engine.evaluate("999999999999999 to base 2")
    #expect(nondecimal.isInteger && nondecimal.decimalDigitCount == 15)
    let sci = await engine.evaluate("2^200 to base 36", form: .scientific)
    #expect(sci.approximate && sci.text.hasSuffix("E60"))
    let rounded = await engine.evaluate("round(sin(2))")
    #expect(rounded.isInteger && !rounded.approximate && rounded.text == "1")
}

@Test func factorsSixtyDigitSemiprime() async throws {
    let semiprime = "368265924740427185245819605693236444457792302212246418854441"
    // A separate calculator measures actual factoring latency even when other tests are queued.
    let start = ContinuousClock.now
    let (status, text) = try evaluateInProcess("factor(\(semiprime))")
    #expect(start.duration(to: .now) < .seconds(2))
    #expect(status == 0 && text == "505323520460169201221392445831 ⋅ 728772578021043806046908271311\n")

    let engine = Engine()
    let square = await engine.evaluate("factor(30011*((2^61-1)*(2^89-1))^2)")
    #expect(square.text == "30011 ⋅ 2305843009213693951² ⋅ 618970019642690137449562111²")
    #expect(await engine.evaluate("isprime(\(semiprime))").text == "false")
    #expect(await engine.evaluate("isprime(2^127-1)").text == "true")
}

@Test func cancellingFactoringReleasesSharedEngine() async throws {
    let hard = "factor((2^127 - 1)*(2^521 - 1))"
    let active = Task { await Engine().evaluate(hard) }
    defer { active.cancel() }
    try await Task.sleep(for: .milliseconds(75))
    let queued = Task { await Engine().evaluate(hard) }
    defer { queued.cancel() }
    try await Task.sleep(for: .milliseconds(25))
    let start = ContinuousClock.now
    queued.cancel()
    active.cancel()
    #expect(await active.value.stopped)
    #expect(await queued.value.stopped)
    #expect(await Engine().evaluate("6*7").text == "42")
    #expect(start.duration(to: .now) < .seconds(5))  // the shared queue may be busy with parallel tests
}

@Test(arguments: ["factor(360)", "factor 360", "factor360", "Factor 360", "FACTOR(360)", "factor (360)", "  factor( 360 )  ",
                  "factorize 360", "factorise(360)", "factors 360", "360 to factors", "360 to factor", "360 → factors", "(360) -> factors",
                  "factor 300 + 60", "factor(3*120)"])
func factorVariants(_ input: String) async {
    #expect(await Engine().evaluate(input).text == "2³ ⋅ 3² ⋅ 5")
}

@Test(arguments: [("factor(360) + 1", "361"), ("2factor(3)", "6"), ("factor(2)*factor(3)", "6"), ("factorial(5)", "120"), ("5!", "120")])
func factorInsideKeepsValue(_ input: String, _ value: String) async {
    #expect(await Engine().evaluate(input).text == value)
}

@Test func factorPolynomial() async {
    #expect(await Engine().evaluate("factor x^4 - 1").text == "(x − 1)(x + 1)(x² + 1)")
    let misspelt = await Engine().evaluate("2^1000 factors")
    #expect(misspelt.message.flatMap { Status.from($0, isError: misspelt.isError) }?.isError == true)
}
