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
    ("5 ft to cm", "152.4 cm"), ("5 ft in cm", "152.4 cm"), ("5ft→cm", "152.4 cm"), ("5 in to cm", "12.7 cm"),
    ("100 C to F", "212 °F"), ("100 °C to °F", "212 °F"), ("100 c in f", "212 °F"),
    ("expand (x+1)^2", "x² + 2x + 1"), ("expand((x+1)^2)", "x² + 2x + 1"), ("(x+1)^2 to expanded", "x² + 2x + 1"),
    ("simplify sin(x)^2+cos(x)^2", "1"),
    ("solve x^2=4", "x = ±2"), ("solve(x^2=4)", "x = ±2"), ("x^2=4", "x = ±2"), ("solve 2x+1=5", "x = 2"),
    ("int x^2", "x³ ∕ 3 + C"), ("integrate x^2", "x³ ∕ 3 + C"), ("integrate(x^2)", "x³ ∕ 3 + C"),
    ("int 0..1 x^2", "1 ∕ 3"), ("∫ 0..1 x^2", "1 ∕ 3"), ("∫0..1 x^2", "1 ∕ 3"), ("integral(x^2, 0, 1)", "1 ∕ 3"), ("int(2.5)", "2"),
    ("10 mod 3", "1"), ("mod(10, 3)", "1"), ("15% of 80", "12"),
    ("gcd(12, 18)", "6"), ("gcd 12 18", "6"), ("mean(1,2,3)", "2"), ("mean 1 2 3", "2"), ("avg(1,2,3)", "2"), ("average 1 2 3", "2"),
    ("5!", "120"), ("fact 5", "120"), ("factorial 5", "120"),
    ("nCr(5,2)", "10"), ("comb(5,2)", "10"), ("binomial(5,2)", "10"), ("5 choose 2", "10"), ("nPr(5,2)", "20"),
    ("2×3", "6"), ("6÷2", "3"), ("2·3", "6"), ("−5+1", "−4"), ("2⁵", "32"), ("2**10", "1024"), ("2(3)", "6"), ("(2)(3)", "6"),
    ("255 to oct", "0o377"), ("255 to roman", "CCLV"),
    ("5 ft IN cm", "152.4 cm"), ("5 in in cm", "12.7 cm"),
    ("5 ft -> cm", "152.4 cm"), ("5 ft into cm", "152.4 cm"),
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
    ("1/3 to decimal", .decimal), ("1/3 in dec", .decimal), ("decimal 1/3", .decimal), ("0.75 to fraction", .fraction),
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
    "5 C to C", "hex e1", "factor(360, 2)", "factor()", "foo_factor(2)", "factorial(3)",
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

@Suite(.serialized) struct SanityVariants {
    @Test(arguments: [
        ("1 lb to 3 kg", "Convert to a unit, not an amount", "3", "kg"),
        ("5 m to 3 m^2", "Convert to a unit, not an amount", "3", "m^2"),
        ("1 lb to kg 3", "Convert to a unit, not an amount", "3", "kg"),
        ("5 km to -m", "Convert to a unit, not an amount", "-", "m"),
        ("5 km to m/2", "Convert to a unit, not an amount", "2", "m"),
        ("5 km to 2", "Convert to a unit, not an amount", "2", ""),
        ("5 to 3", "Convert to a unit, not an amount", "3", ""),
        ("3 in 2", "Convert to a unit, not an amount", "2", ""),
        ("6 into 3", "Convert to a unit, not an amount", "3", "6 / 3"),
        ("5 kg to m/s", "Can't convert to incompatible units", "m/s", nil),
        ("2 m to s^-1", "Can't convert to incompatible units", "s^-1", nil),
        ("5 m/s to s", "Can't convert to incompatible units", "s", nil),
        ("60 km/h to h", "Can't convert to incompatible units", "h", nil),
        ("5 J to N", "Can't convert to incompatible units", "N", nil),
        ("5 N to kg", "Can't convert to incompatible units", "kg", nil),
        ("1 V to A", "Can't convert to incompatible units", "A", nil),
        ("1 kWh to W", "Can't convert to incompatible units", "W", nil),
        ("g to m/s^2", "Can't convert to incompatible units", "g", "g0"),
        ("2 h to h min", "Convert to one unit", "min", "h"),
        ("5 kg to lb oz", "Convert to one unit", "oz", "lb"),
        ("150 min to h+min", "Convert to one unit", "min", "h"),
        ("70 in to ft in", "Convert to one unit", "in", "ft"),
        ("5 km to m, ft", "Convert to one unit", "ft", "m"),
        ("5 kg to lb and oz", "Convert to one unit", "oz", "lb"),
        ("3 to ft", "3 has no unit", "3", nil),
        ("12:30 to h", "12:30 has no unit", "12:30", nil),
        ("20 degC", "Unknown name degC", "degC", "°C"),
        ("5 wk", "Unknown name wk", "wk", nil),
        ("5 kM to m", "Unknown name kM", "kM", nil),
        ("5 MM to m", "Unknown name MM", "MM", nil),
        ("5 mo", "Unknown name mo", "mo", "month"),
        ("5 km to pi", "pi isn’t a unit", "pi", nil),
        ("5 km to x", "x isn’t a unit", "x", nil),
        ("5 km to c to m", "c isn’t a unit", "c", nil),
        ("70 in to ft+in to cm", "Convert to one unit", "in", "ft"),
        ("5 km to %", "% isn’t a unit", "%", nil),
        ("5 kg to kg/kg", "kg/kg isn’t a unit", "kg/kg", nil),
        ("5 ft 10 to cm", "Add a unit to 10", "10", "10 in"),
        ("2 lbs to kg", "Unknown name lbs", "lbs", "lb"),
        ("5 mins", "Unknown name mins", "mins", "min"),
        ("5 yrs", "Unknown name yrs", "yrs", "yr"),
        ("5 secs", "Unknown name secs", "secs", "s"),
        ("5 sec", "Unknown name sec", "sec", "s"),
        ("5 km TO m", "Unknown name TO", "TO", "to"),
        ("floor(2.5, 1)", "floor takes 1 argument", "1", "round(2.5, 1)"),
        ("sqrt 16 9", "sqrt takes 1 argument", "9", nil),
        ("sqrt(2 3)", "Missing operator", " ", " × "),
        ("sum(1+2,2,3)", "sum adds a term over a range", "sum", "total(1+2, 2, 3)"),
        ("atan(1, 2)", "atan takes 1 argument", "2", "atan2(1, 2)"),
        ("mod(10, 3, 2)", "mod takes 2 arguments", "2", nil),
        ("sum(1,2,3)", "sum adds a term over a range", "sum", "total(1, 2, 3)"),
        ("sum 1 2 3", "sum adds a term over a range", "sum", "total(1, 2, 3)"),
        ("sum([1,2,3])", "sum adds a term over a range", "sum", "total(1, 2, 3)"),
        ("product(2,3,4)", "product multiplies a term over a range", "product", "2 × 3 × 4"),
        ("10 max 3", "max goes before its arguments", "max", "max(10, 3)"),
        ("10C3", "C goes before its arguments", "C", "10 choose 3"),
        ("int 0..1", "Add a function after 0..1", "0..1", nil),
        ("1..5", ".. marks integral bounds", "1..5", "1...5"),
        ("= 2+2", "Nothing before =", "=", ""),
        ("2 *** 3", "Extra *", "*", ""),
        ("5$", "Unknown name $", "$", nil),
        ("2E + 1", "Unknown name E", "E", nil),
        ("0x1G", "G isn’t a hex digit", "G", " "),
        ("0b11m", "m isn’t a binary digit", "m", " "),
        ("0o18", "8 isn’t an octal digit", "8", nil),
        ("0b102", "2 isn’t a binary digit", "2", nil),
        ("5 km to m^(1/2)", "Convert to a unit, not an amount", "1", nil),
        ("5 km to m^0.5", "Convert to a unit, not an amount", "0.5", nil),
        ("5 km to 2^m", "Convert to a unit, not an amount", "2", nil),
        ("1 lb to (3 kg)", "Convert to a unit, not an amount", "3", "kg"),
        ("1 lb in 3 kg", "Convert to a unit, not an amount", "3", "kg"),
        ("1,2,3", "Missing operator", ",", nil),
        ("1,000,00", "Missing operator", ",", nil),
        ("1 000,5", "Missing operator", ",", nil),
        ("1e3_000", "Write the exponent without separators", "_", nil),
        ("1e3 000", "Write the exponent without separators", " ", nil),
        ("5 pt to mL", "pt is points", "pt", nil),
        ("2 add 3", "add goes before its arguments", "add", "add(2, 3)"),
        ("factor 12 18", "Missing operator", " ", " × "),
        ("solve 2 3", "Missing operator", " ", " × "),
        ("255 to base 37", "Base needs a whole number from 2 to 36", "37", "36"),
        ("255 to base -2", "Base needs a whole number from 2 to 36", "-2", "36"),
        ("% of 20", "% needs a number before it", "%", nil),
        ("50%%", "% needs a number before it", "%", ""),
        ("50% of", "of needs an amount", "of", ""),
        ("today + 1", "Add a duration, not a number", "1", "1 day"),
        ("1e3.5", "The exponent after e must be whole", ".5", nil),
        ("1.000.000", "Use . once", ".", "1000000"),
        ("1,5", "Use a decimal point", ",", "1.5"),
        ("2 3", "Missing operator", " ", " × "),
        ("m 2 3", "Missing operator", " ", " × "),
        ("binary", "binary needs a value", "binary", nil),
        ("hex", "hex needs a value", "hex", nil),
        ("ans + 1", "No answer yet", "ans", nil),
    ])
    func sanityErrors(_ input: String, _ message: String, _ wave: String, _ fix: String?) async {
        let answer = await Engine().evaluate(input)
        #expect(answer.isError)
        let status = answer.message.flatMap { Status.from($0, isError: answer.isError, input: input) }
        #expect(status.map { String($0.text.characters) } == message)
        #expect(answer.diagnostic?.range.map { (input as NSString).substring(with: $0) } == wave)
        #expect(answer.diagnostic?.fix?.replacement == fix)
    }

    @Test(arguments: [
        ("2 s to Hz", "Inverted", nil), ("5 kg to 1/kg", "Inverted", nil), ("1 m to 1/m", "Inverted", nil),
        ("0.5 Hz to s", "Inverted", nil),
        ("5 C", "C is coulombs", "°C"), ("5 F", "F is farads", "°F"),
        ("sin 30", "In radians", "sin 30°"), ("cos 60", "In radians", "cos 60°"),
        ("2,", "Ignored the extra ,", ""), (",2", "Ignored the extra ,", ""), ("2;", "Ignored the extra ;", ""),
        ("15 % 80", "Read % as mod", "15% of 80"), ("e^ipi", "Read as (e^i)π", "e^(iπ)"),
        ("e^2pi", "Read as (e^2)π", "e^(2π)"), ("e^i pi", "Read as (e^i)π", "e^(iπ)"),
        ("0.1 to oct", "No terminating base-8 representation", nil), ("-5 to roman", "Roman needs a whole number from 1 to 9999", nil),
        ("5 km to roman", "Roman needs a whole number from 1 to 9999", nil),
        ("1/3 to bijective", "Bijective needs a positive whole number", nil),
        ("360 km to factors", "Factored needs a whole number", nil), ("1/3 to factors", "Factored needs a whole number", nil),
        ("factor 360 to hex", "Pick one: factored or hex", ""), ("255 to oct to factors", "Pick one: octal or factored", ""),
    ])
    func sanityWarnings(_ input: String, _ message: String, _ fix: String?) async {
        let answer = await Engine().evaluate(input)
        #expect(!answer.isError && !answer.text.isEmpty)
        #expect(answer.message.flatMap { Status.from($0, isError: answer.isError, input: input) }
            .map { String($0.text.characters) } == message)
        #expect(answer.diagnostic?.fix?.replacement == fix)
    }

    @Test(arguments: [
        ("1,000", "1000"), ("1,234.56", "1234.56"), ("1 000 000", "1000000"), ("1_000", "1000"),
        ("1 1/2", "3/2"), ("5 1/2 in to cm", "5.5 in to cm"), ("1920x1080", "1920 × 1080"),
        ("2 X 3", "2*3"), ("2x", "2*x"), ("0x3", "3"), ("0x1e3", "483"), ("0x1.8", "3/2"), ("0x1p3", "8"),
        ("0o17", "15"), ("hex ff", "255"), ("hex(ff)", "255"),

        ("20 degrees C to F", "68 °F"), ("20 degrees Celsius to Fahrenheit", "68 °F"), ("20° C to F", "68 °F"),
        ("20 deg C", "20°C"), ("(100 C) to F", "212 °F"), ("2 A * 3 s to C", "6 coulombs"),
        ("5 fl oz to mL", "5 floz to mL"), ("5 cu ft to L", "5 ft^3 to L"),
        ("1 light year to m", "1 lightyear to m"),
        ("1 metric ton to kg", "1000 kg"), ("1 US gallon to L", "1 gal to L"), ("1 imperial gallon to L", "1 gal_UK to L"),
        ("5 km in m in ft", "5 km to m to ft"), ("5 km in m to ft", "5 km to m to ft"),
        ("int 2.5", "int(2.5)"), ("int pi", "3"),
        ("gcd(4, 0)", "4"), ("gcd(0, -5)", "5"), ("lcm(4, 0)", "0"),
        ("gcd(4, 6, 8)", "2"), ("total(1,2,3)", "6"), ("sum(x, 1, 10)", "55"), ("max(1, 5)", "5"),
        ("floor([2.5, 1])", "[2, 1]"), ("2, ", "2"), ("1, 2, 3", "[1, 2, 3]"),
        ("10 % 3", "1"), ("5%3", "2"), ("20 + 10% of 5", "20.5"),
        ("e^(ipi)", "-1"), ("2^3x", "8*x"), ("2e", "2*e"), ("1e3", "1000"), ("2E3", "2000"),
        ("0.5", ".5"), ("5.", "5"), ("5'10\" to cm", "5 ft 10 in to cm"),
    ])
    func sanityReadings(_ input: String, _ canonical: String) async {
        let engine = Engine()
        let answer = await engine.evaluate(input)
        let expected = await engine.evaluate(canonical)
        #expect(!answer.isError && !expected.isError && answer.text == expected.text,
                "\(input): \(answer), \(canonical): \(expected)")
    }

    @Test(arguments: [
        ("5 km per h", "5 km ∕ h"), ("5 miles per hour to km/h", "8.04672 km ∕ h"), ("5 kph", "5 km ∕ h"),
        ("5 per h", "(25 ∕ 18) mHz"), ("3 hrs", "3 h"), ("5 inches", "5 in"), ("1 mi to km", "1.609344 km"),
        ("1 mile to km", "1.609344 km"), ("5 ml", "5 mL"), ("5 m2", "5 m²"), ("5 ft2", "5 ft²"),
        ("5 cups to mL", "1200 mL"), ("5 tsp", "1 tbsp + 2 tsp"), ("5 ft 10 in", "5 ft + 10 in"),
        ("1 lb 4 oz", "1 lb + 4 oz"), ("kg to lb", "(100000000 ∕ 45359237) lb"),
        ("5 km to miles", "3 mi + 188 yd + (304 ∕ 127) in"), ("150 min to h", "2 h + 30 min"),
        ("1 month to days", "30 d + 10 h + 30 min"), ("1 year to s", "31557600 s"), ("1 fortnight to days", "14 d"),
        ("5 a to m^2", "500 m²"), ("5 t to kg", "5000 kg"), ("5 G", "5G"), ("5 e", "5e"), ("c to m/s", "299792458 m ∕ s"),
        ("5 c", "(149896229 ∕ 100000000) km ∕ μs"), ("planck to J*s", "6.62607015E−34 J⋅s"), ("5% of 10 kg", "500 g"),
        ("10 kg + 5%", "10.5 kg"), ("10 kg - 10%", "9 kg"), ("5 km to hex", "5 km"), ("5 km to base 3", "12 km"), ("5 km to BASE 3", "12 km"),
        ("5 m to decimal", "5 m"), ("5 GB to MB", "5000 MB"), ("5 GiB to GB", "5.36870912 GB"),
        ("5 MB to bits", "40000000 bits"), ("5 km to mixed", "2 nmi + 1.296 km"), ("5 yr", "5 a_j"),
        ("60 km/h to m", "60000 m ∕ h"), ("1 L to m", "0.001 m³"), ("1 acre to m", "(316160658 ∕ 78125) m²"),
        ("5 km^2 to m", "5000000 m²"), ("1 Hz to s", "1 s^−1"), ("1 N to kg*m/s^2", "1 kg⋅m ∕ s²"), ("5 m² to m²", "5 m²"),
        ("5 m² to m^+2", "5 m²"), ("5 m² to m^(2)", "5 m²"), ("1:30:00 to s", "5400 s"), ("5 sq ft", "5 ft²"),
        ("5 kn", "5 knots"), ("5 mph", "5 mph"), ("5 ms", "5 ms"), ("5 mS", "5 mS"), ("5 Ms", "57 d + 20 h + 53 min + 20 s"),
        ("2 plus 2", "4"), ("2 times 3", "6"), ("2 minus 1", "1"), ("10 percent", "1 ∕ 10"), ("-2^2", "−4"),
        ("2^3^2", "512"), ("6/2(1+2)", "1"), ("1/2x", "1 ∕ (2x)"), ("1/2 x", "x ∕ 2"), ("3(4)", "12"), ("(3)4", "12"),
        ("(1+2)(3+4)", "21"), ("sin 2x", "sin(2x)"), ("sin cos(1)", "0.51439526"), ("2 ++ 3", "5"), ("2 -- 3", "5"),
        ("10 - - 2", "12"), ("2 +- 3", "−1"), ("2 ** 3", "8"), ("2 // 3", "0"), ("7 // 2", "3"), ("10 mod 3 mod 2", "1"),
        ("mod 7 3", "1"), ("-7 mod 3", "2"), ("7 mod -3", "−2"), ("7 mod 2.5", "2"), ("5!!", "15"), ("6!!", "48"),
        ("3!!", "3"), ("3!^2", "36"), ("2^3!", "64"), ("-3!", "−6"), ("5!3", "360"), ("2 ! 3", "6"), ("fib(-1)", "1"),
        ("fib(0.5)", "√(10 + 10 ⋅ √(5)) ∕ 10"), ("nCr(3, 5)", "0"), ("nCr(5.5, 2)", "99 ∕ 8"), ("nCr(-5, 2)", "15"),
        ("5 choose 2.5", "10.864977"), ("gcd(4.5, 3)", "3 ∕ 2"), ("nPr(3, 5)", "0"), ("inv(2)", "1 ∕ 2"),
        ("pow(2, 3, 5)", "3"), ("sqrt(-4)", "2i"), ("ln(0)", "−∞"), ("ln(-1)", "iπ"),
        ("asin(2)", "1.5707963 − 1.3169579i"), ("2 & 3", "2"), ("2 | 3", "3"), ("2 xor 3", "1"), ("3 and 4", "1"),
        ("not 1", "0"), ("-5 to hex", "−5"), ("-128 to binary", "−128"), ("0xff.f", "4095 ∕ 16"), ("0X1F", "31"),
        ("0xff + 0b1", "256"), ("255h", "10 d + 15 h"), ("1E3 to hex", "1000"),
        ("1e400", "10000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"),
        ("10^100 to binary", "10000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"),
        ("20! to hex", "2432902008176640000"), ("2^64 to sci", "18446744073709551616"), ("5e", "5e"), ("3i", "3i"),
        ("ie", "ie"), ("ipi", "iπ"), ("2 pi", "2π"), ("i^2", "−1"), ("e^(i*pi)", "−1"), ("(-8)^(1/3)", "1 + √(3)i"),
        ("0^(1/2)", "0"), ("50%", "1 ∕ 2"), ("20 + 10%", "22"), ("20 * 10%", "2"), ("50% + 50%", "1"),
        ("10% * 10%", "1 ∕ 100"), ("100% to hex", "1"), ("2.0 to hex", "2"), ("sqrt(2)^2 to hex", "2"),
        ("sin(pi) to hex", "0"), ("ln(e^3) to factors", "3"), ("2^0.5 * 2^0.5 to factors", "2"),
        ("2^67-1 to factors", "193707721 ⋅ 761838257287"), ("x^2-1 to factors", "(x − 1)(x + 1)"),
        ("-12 to factors", "−2² ⋅ 3"), ("0 to factors", "0"), ("1 to factors", "1"), ("255 to base pi", "21230.00010102101"),
        ("255 to base e", "112111.121101101211"), ("4000 to roman", "MMMM"),
        ("1...5", "[1  2  3  4  5]"),
        ("5 in x", "5x in"), ("g0 to m/s^2", "9.80665 m ∕ s²"), ("5 cm to mm to cm", "5 cm"),
        ("5 km to m to ft", "16404 ft + (304 ∕ 127) in"),
    ])
    func sanityNearMisses(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        #expect(!answer.isError && answer.text == expected, "\(input): \(answer)")
        if input == "0X1F" { #expect(answer.message == nil) }
    }

    @Test(arguments: ["today + 1 day", "now + 1 hour", "tomorrow"])
    func sanityDateDurations(_ input: String) async {
        let answer = await Engine(clock: { Date(timeIntervalSince1970: 1_709_166_600) }).evaluate(input)
        #expect(!answer.isError && answer.message == nil)
        if input == "today + 1 day" {
            #expect(answer.kind == .date && answer.text == "Fri, Mar 1, 2024")
        } else {
            #expect(answer.text.wholeMatch(of: /"\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2})?"/) != nil)
        }
    }

    @Test(arguments: [
        ("12 km/h to min/km", "5 min ∕ km"),
        ("5 min/km to km/h", "12 km/h"),
        ("add 2 3", "5"),
    ])
    func silentReadings(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        #expect(!answer.isError && answer.message == nil && answer.text == expected)
    }

    @Test(arguments: [
        ("nCr(5)", "nCr needs two numbers"),
        ("gcd(4,)", "gcd needs two numbers"),
        ("isprime(4.5)", "isprime needs a whole number ≥ 0"),
    ])
    func typedArgumentMessages(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        #expect(answer.message.flatMap { Status.from($0, isError: answer.isError, input: input) }
            .map { String($0.text.characters) } == expected)
    }

    @Test func scientificAndCodeKeepTheMagnitude() async {
        let engine = Engine()
        #expect(await engine.evaluate("-2^64", form: .scientific).text == "−1.845E19")
        #expect(await engine.evaluate("0.000001234", form: .scientific).text == "1.234E−6")
        let exact = await engine.evaluate("1e-20")
        #expect(!exact.text.contains("E") && exact.text.contains("10"))
        let tiny = await engine.evaluate("1e-400 to code")
        #expect(tiny.tree?.code(.python) == #"__import__("fractions").Fraction(1, 10**400)"#)
        #expect(tiny.tree?.latex.contains("\\times 10^{400}") == true)
        for input in ["1e+", "1e-", "1E", "0x", "2 + 1e+", "1e+ to hex"] {
            let answer = await engine.evaluate(input)
            #expect(answer.unfinished && answer.text.isEmpty)
        }
    }

    @Test @MainActor func sanityDisplayReadings() {
        #expect(Reading.numbers("1,000", display: true).0 == "1000")
        let multiplication = InputSyntax("1920x1080").nodes
        guard multiplication.count == 3, case .text(" × ") = multiplication[1] else {
            Issue.record("Expected a multiplication sign in the input")
            return
        }
        let mixed = InputSyntax("1 1/2").nodes
        guard mixed.count == 3, case .divide(.number("1"), .number("2")) = mixed[2] else {
            Issue.record("Expected a mixed number in the input")
            return
        }
    }
}
