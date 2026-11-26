import Foundation
import Testing
@testable import Sangi

@Test(arguments: [("log 100", "2"), ("LOG(1000)", "3"), ("log(100", "2"), ("2 + log(100)", "4"),
                  ("log(pow(10, 3))", "3")])
func bareLogUsesBaseTen(_ input: String, _ expected: String) async {
    let answer = await Engine().evaluate(input)
    #expect(answer.text == expected)
    #expect(answer.logReading == "log₁₀")
    #expect(!answer.isError && answer.message == nil)
}

@Test(arguments: [("ln e", "1"), ("log(8, 2)", "3"), ("log(8;2)", "3"), ("log_2(8)", "3"), ("log 8 2", "3")])
func explicitLogBasesStayIntact(_ input: String, _ expected: String) async {
    let answer = await Engine().evaluate(input)
    #expect(answer.text == expected)
    #expect(answer.logReading == nil && !answer.isError && answer.message == nil)
}

/// Each way of writing the same thing gives the same answer.
@Test(arguments: [
    ("sqrt(16)", "4"), ("sqrt 16", "4"), ("sqrt16", "4"), ("Sqrt(16)", "4"), ("SQRT 16", "4"), ("√16", "4"), ("√(16)", "4"),
    ("sin(pi/2)", "1"), ("Sin(Pi/2)", "1"), ("sin(90°)", "1"), ("sin 90 deg", "1"), ("sin 90 degrees", "1"),
    ("log2 8", "3"), ("log_2(8)", "3"), ("log(8, 2)", "3"), ("log10(100)", "2"), ("ln e", "1"),
    ("5 ft to cm", "(762 ∕ 5) cm"), ("5 ft in cm", "(762 ∕ 5) cm"), ("5ft→cm", "(762 ∕ 5) cm"), ("5 in to cm", "(127 ∕ 10) cm"),
    ("100 C to F", "212 °F"), ("100 °C to °F", "212 °F"), ("100 c in f", "212 °F"),
    ("expand (x+1)^2", "x² + 2x + 1"), ("expand((x+1)^2)", "x² + 2x + 1"), ("(x+1)^2 to expanded", "x² + 2x + 1"),
    ("simplify sin(x)^2+cos(x)^2", "1"),
    ("solve x^2=4", "x = 2 || x = −2"), ("solve(x^2=4)", "x = 2 || x = −2"), ("x^2=4", "x = 2 || x = −2"), ("solve 2x+1=5", "x = 2"),
    ("int x^2", "x³ ∕ 3 + C"), ("integrate x^2", "x³ ∕ 3 + C"), ("integrate(x^2)", "x³ ∕ 3 + C"),
    ("int 0..1 x^2", "1 ∕ 3"), ("∫ 0..1 x^2", "1 ∕ 3"), ("∫0..1 x^2", "1 ∕ 3"), ("integral(x^2, 0, 1)", "1 ∕ 3"), ("int(2.5)", "2"),
    ("10 mod 3", "1"), ("mod(10, 3)", "1"), ("15% of 80", "12"),
    ("gcd(12, 18)", "6"), ("gcd 12 18", "6"), ("mean(1,2,3)", "2"), ("mean 1 2 3", "2"), ("avg(1,2,3)", "2"), ("average 1 2 3", "2"),
    ("5!", "120"), ("fact 5", "120"), ("factorial 5", "120"),
    ("nCr(5,2)", "10"), ("comb(5,2)", "10"), ("binomial(5,2)", "10"), ("5 choose 2", "10"), ("nPr(5,2)", "20"),
    ("2×3", "6"), ("6÷2", "3"), ("2·3", "6"), ("−5+1", "−4"), ("2⁵", "32"), ("2**10", "1024"), ("2(3)", "6"), ("(2)(3)", "6"),
    ("255 to oct", "377"), ("255 to roman", "CCLV"),
    ("5 ft IN cm", "(762 ∕ 5) cm"), ("5 in in cm", "(127 ∕ 10) cm"),
    ("5 ft -> cm", "(762 ∕ 5) cm"), ("5 ft into cm", "(762 ∕ 5) cm"),
    ("100 C→F", "212 °F"), ("100C->F", "212 °F"), ("273.15 K to C", "0 °C"),
    ("int (2.5)", "2"), ("INT (2.5)", "2"), ("int2.5", "2"), ("int-2.5", "−2"), ("∫x^2", "x³ ∕ 3 + C"),
    ("gcd  12\t18", "6"), ("GCD 1.2e1 18", "6"), ("gcd +12 18", "6"), ("gcd 12, 18", "6"),
    ("1+(5 choose 2)", "11"), ("floor(5 choose 2)", "10"), ("1e1 choose +2", "45"),
    ("(2+3) choose (3-1)", "10"), ("(2+3) choose (3-1", "10"),
    ("2factor(6)", "12"), ("2factor(6", "12"), ("2factor(factor(6))", "12"),
    ("factor(360", "2³ ⋅ 3² ⋅ 5"), ("factor(gcd(360, 720", "2³ ⋅ 3² ⋅ 5"),
    ("expand((x+1)^2", "x² + 2x + 1"), ("simplify(sin(x)^2+cos(x)^2", "1"),
    ("integral(x^2", "x³ ∕ 3 + C"), ("inv(3, 7", "5"),
])
func sameAnswer(_ input: String, _ expected: String) async {
    let answer = await Engine().evaluate(input)
    #expect(answer.text == expected && !answer.isError, "\(input): \(answer)")
}

/// Asking for a form in words picks that form.
@Test(arguments: [
    ("255 to hex", AnswerForm.hex), ("255 in hex", .hex), ("255 → hex", .hex), ("255 -> hex", .hex), ("255 as hexadecimal", .hex),
    ("hex 255", .hex), ("255 to bin", .binary), ("255 to binary", .binary), ("binary 255", .binary),
    ("1/3 to decimal", .decimal), ("1/3 in dec", .decimal), ("decimal 1/3", .decimal), ("0.75 to fraction", .exact),
    ("2^200 to sci", .scientific), ("2^200 in scientific", .scientific), ("sqrt(8) to latex", .latex), ("sqrt(8) as python", .code),
    ("bin 255", .binary), ("hex −255", .hex), ("hex 2×3", .hex), ("scientific 1e16", .scientific),
    ("hex 255 to binary", .binary),
])
func namedForm(_ input: String, _ form: AnswerForm) {
    #expect(Reading(input).form == form)
}

/// Words libqalculate would split into units, or guess at, are named back as unknown.
@Test(arguments: [
    "kmh", "abc", "integer(2.5)", "2^1000 factors", "sqrt",
    "kmh/kmh", "5 m to kmh", "5 m to inchh",
])
func unknownNames(_ input: String) async {
    let answer = await Engine().evaluate(input)
    #expect(answer.message.flatMap { Status.from($0, isError: answer.isError) }?.isError == true, "\(input): \(answer)")
}

@Test(arguments: [
    ("5 in cos(0)", "5 in * cos(0)"), ("5 in / s", "5 inches / s"), ("5 in x", "5 in * x"), ("5 in sinx", "5 in * sin(x)"),
    ("m 2 3", "23 m"),
    ("2xy", "2*x*y"), ("sinx", "sin(x)"), ("2xy m", "2*x*y*m"), ("2xy + 2 m", "2*x*y + 2 m"),
    ("sinx * 5 m", "sin(x) * 5 m"), ("3m sinx", "3 m * sin(x)"), ("factor-360", "factor(-360)"),
])
func equivalentExpressions(_ input: String, _ canonical: String) async {
    let engine = Engine()
    let answer = await engine.evaluate(input)
    let expected = await engine.evaluate(canonical)
    #expect(answer.text == expected.text && !answer.isError && !expected.isError,
            "\(input): \(answer), \(canonical): \(expected)")
}

@Test(arguments: [
    "m 2 3", "5 C to C", "hex e1", "factor(360, 2)", "factor()", "foo_factor(2)", "factorial(3)",
    #""factor(3)""#, #"length("factor(3)")"#, #""15% of 80 and 5 choose 2""#,
])
func ordinarySyntaxIsUnchanged(_ input: String) {
    let reading = Reading(input)
    #expect(reading.expression == input && reading.form == nil && !reading.factor && !reading.expand)
}

@Test func messageSeverityIsPreserved() {
    #expect(Status.from("Integral assumed real", isError: false) == nil)
    #expect(Status.from("Integral assumed real", isError: true)?.isError == true)
    #expect(Status.from("Unknown name \"assumed real\"", isError: true)?.isError == true)
    let extraOperator = "Misplaced operator(s) \"+\" ignored"
    #expect(Status.from(extraOperator, isError: false)?.isError == false)
    #expect(Status.from(extraOperator, isError: true)?.isError == true)
}

/// Units: compound names and partial conversions answer; mismatched dimensions are named.
@Test(arguments: ["1 kWh to J", "5 Nm", "2000 mAh", "60 km/h to m", "1.5 h", "1 h + 30 min", "5 ft to cm"])
func unitsAnswer(_ input: String) async {
    let answer = await Engine().evaluate(input)
    #expect(!answer.isError && !answer.text.isEmpty, "\(input): \(answer)")
}

@Test(arguments: ["5 kg + 3 m", "5 kg to m"])
func unitsMismatch(_ input: String) async {
    #expect(await Engine().evaluate(input).isError, "\(input)")
}
