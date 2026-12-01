import AppKit
import Testing
@testable import Sangi

@Test func regionalNumbersAndUnicodeDigits() async {
    #expect(Reading.numbers("3,141", decimalComma: true).0 == "3.141")
    #expect(Reading.numbers("1_234,5 + 1 234,5 + 1'234,5", decimalComma: true).0 == "1234.5 + 1234.5 + 1234.5")
    #expect(Reading.numbers("gcd(12,18) + [1,5] + 1.5", decimalComma: true).0 == "gcd(12,18) + [1,5] + 1.5")
    #expect(Reading.numbers("3,141", decimalComma: false).0 == "3141")
    #expect(Reading.numbers("12,345,678", decimalComma: true).1?.isError == true)
    #expect(Reading.numbers("1,234.5", decimalComma: true).1?.isError == true)
    #expect(Reading.numbers("1,5", decimalComma: false).1?.message == "Use a decimal point")

    #expect(Reading.assignment(in: "ｖ＝１２")?.name == "v")
    let engine = Engine()
    for (source, expected) in [("١٢+٣", "15"), ("٣٫٥ × 2", "7"), ("१२+३", "15"), ("１２＋３", "15"), ("２²", "4")] {
        #expect((await engine.evaluate(source)).text == expected, Comment(rawValue: source))
    }
}

@Test func angleSettingsReachNestedCallsPlotsAndConversions() async throws {
    let engine = Engine()
    var degrees = MathOptions()
    degrees.degrees = true
    for source in ["atan2(1,1)", "arctan2(1,1)", "atan2(1,1)+atan(1)", "sin(atan2(1,1))",
                   "cis(90)", "cis 90", "cis(90°)", "exp(i*pi)", "asin(1/2) to rad", "asin(1/2) to degrees", "arg(1+i) to deg", "atan2(1,1) to radians"] {
        let answer = await engine.evaluate(source, math: degrees)
        let expected: [String: String] = ["atan2(1,1)": "45", "arctan2(1,1)": "45", "atan2(1,1)+atan(1)": "90",
            "sin(atan2(1,1))": "1 ∕ √(2)", "cis(90)": "i", "cis 90": "i", "cis(90°)": "i", "exp(i*pi)": "−1",
            "asin(1/2) to rad": "(π ∕ 6) rad", "asin(1/2) to degrees": "30°", "arg(1+i) to deg": "45°", "atan2(1,1) to radians": "0.25π rad"]
        #expect(!answer.isError && answer.text == expected[source], Comment(rawValue: "\(source) → \(answer.text)"))
    }
    for math in [MathOptions(), degrees] {
        let answer = await engine.evaluate("plot atan2(x,1)", math: math)
        guard case .plot(let curves) = answer.tree else { Issue.record("Inverse angle did not plot"); continue }
        let endpoint = try #require(curves.first?.segments.last?.last?.y)
        #expect(abs(endpoint - (math.degrees ? 84.2894 : 1.47113)) < 0.001)
    }
}

@Test func decimalIntervalsKeepTheirBoundsAndApproximateScalarsOfferDecimal() async {
    let engine = Engine()
    var math = MathOptions()
    math.decimalPlaces = 0
    for source in ["floor(100*x)=1", "ceil(100*x)=1", "trunc(100*x)=0", "round(x)=-1", "floor(10^40*x)=1"] {
        let exact = await engine.evaluate(source, math: math)
        let decimal = await engine.evaluate(source, form: .decimal, math: math)
        #expect(!decimal.approximate, Comment(rawValue: "\(source) → \(decimal.text)"))
        guard case .interval(_, let lower, let upper, let closedLower, let closedUpper) = exact.tree,
              case .interval(_, let decimalLower, let decimalUpper, let left, let right) = decimal.tree else {
            Issue.record("Missing interval for \(source)")
            continue
        }
        #expect(closedLower == left && closedUpper == right)
        for (a, b) in [(lower, decimalLower), (upper, decimalUpper)] {
            let exactValue = await engine.evaluate(a.exactCopy(.plain) ?? "")
            let decimalValue = await engine.evaluate(b.exactCopy(.plain) ?? "")
            #expect(!decimalValue.isError && exactValue.text == decimalValue.text, Comment(rawValue: decimal.text))
        }
    }
    #expect((await engine.evaluate("sin(1)", canonical: true)).hasDecimal)
}

@Test @MainActor func xorValidatesEverySpellingAndFixesOnlyTheOffendingCaret() async {
    let model = barWithTestEditor()
    model.math.caretIsXOR = true
    model.input = "(2^3)+i^2"
    await model.waitForEvaluation()
    #expect(model.diagnostic?.fix?.range == NSRange(location: 7, length: 1))
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "(2^3)+i**2" && model.answer == "0")
    for source in ["0*(x xor 2)", "0*(x ⊕ 2)", "0*(1.5 XOR 3)", "0*(1.5 xor 3)+5^3"] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.status?.isError == true && model.diagnostic?.fix == nil)
    }
    model.input = "[5^3 6^1; 2**3 2³]"
    await model.waitForEvaluation()
    #expect(model.answer == "[6  7; 8  8]" && model.status == nil)
    model.input = "factor(360)"
    await model.waitForEvaluation()
    #expect(model.shownForm == .factors && model.copyText == "2**3*3**2*5")
}

@Test func explicitMultiplicationKeepsOperatorsUnitsAndMatrixBoundaries() async {
    let engine = Engine()
    var math = MathOptions()
    math.implicitMultiplication = false
    for source in ["x²", "(x+1)²", "2 times 3", "5 DIV 3", "10 m s", "[2 x]", "[2 (x); 3 (x)]", "[2*x 3]"] {
        #expect(!(await engine.evaluate(source, math: math)).isError, Comment(rawValue: source))
    }
    for source in ["2 m x", "2 kg (3)", "2 kg sqrt 3", "[2 x, 3; 4,5]", "[[2 x,3],[4,5]]"] {
        #expect((await engine.evaluate(source, math: math)).message == "Use * for multiplication", Comment(rawValue: source))
    }
}

@Test @MainActor func codeRespectsNumericAndTypeLimits() async throws {
    let model = BarModel()
    model.codeLanguage = .swift
    for source in ["9007199254740993 to code", "1e-320 to code", "sqrt(-2) to code", "[] to code",
                   "5 km/h to m/s to code", "solve x^2=4 to code"] {
        model.input = source
        await model.waitForEvaluation()
        #expect(!model.forms.contains(.code), Comment(rawValue: source))
    }
    model.input = "sqrt(2) to code"
    await model.waitForEvaluation()
    model.codeLanguage = .python
    #expect(model.copyText == "Foundation.sqrt(2.0)" && model.note == "in Swift")
    await model.waitForEvaluation()
    #expect(model.copyText == "math.sqrt(2)" && model.note == "in Python")

    for (source, part) in [("2^20000", "0x"), ("1e-400", "Fraction("), ("1e400+1/3", "Fraction("), ("sqrt(-2)", "1j"), ("[]", "[]")] {
        model.input = source + " to code"
        await model.waitForEvaluation()
        #expect(model.shownForm == .code && model.copyText?.contains(part) == true, Comment(rawValue: source))
    }
    for source in ["1e-400*pi", "[1e-400*x, 2]"] {
        model.input = source + " to code"
        await model.waitForEvaluation()
        #expect(!model.forms.contains(.code), Comment(rawValue: source))
    }
}

@Test @MainActor func factorVerbsSelectFactorsAndCapturedFormsDoNotResample() async throws {
    let model = BarModel()
    for source in ["factor 360", "factor(360)", "factorize360", "360 as primes"] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.shownForm == .factors && model.forms == AnswerForm.integer && model.note == "24 divisors")
    }
    model.input = "(-rand(10^12))"
    await model.waitForEvaluation()
    let original = try #require(model.copyText)
    model.select(.hex)
    await model.waitForEvaluation()
    let hexadecimal = try #require(model.copyText)
    #expect((await Engine().evaluate(hexadecimal)).tree?.exactCopy(.plain) == original)
}

@Test @MainActor func longNumbersParseAndFormatsKeepEveryDigitOrReportTheLimit() async throws {
    let model = BarModel()
    model.input = "1" + String(repeating: "0", count: 99_999)
    await model.waitForEvaluation()
    #expect(model.copyText == model.input)
    model.input = "2^2^20"
    await model.waitForEvaluation()
    model.select(.scientific)
    model.input = "2+2"
    await model.waitForEvaluation()
    #expect(model.answer == "4")

    let engine = Engine()
    let base = await engine.evaluate("2^100000+1 to base 2")
    #expect(!base.approximate && base.text.hasPrefix("0b1") && base.text.hasSuffix("1"))
    let binary = await engine.evaluate("(-2^100000-1)", form: .binary)
    #expect(!binary.approximate && binary.text.last == "1" && binary.text.filter({ "01".contains($0) }).count >= 100_001)
    let factor = await engine.evaluate("factor(2^332192)")
    #expect(!factor.stopped && factor.text == "2^332192")
    let factorial = await engine.evaluate("210000!")
    #expect(!factorial.approximate && factorial.decimalDigitCount == 1_026_468 && factorial.text.count == factorial.decimalDigitCount)
    #expect((await engine.evaluate("2^10000000")).message == "Answer has too many digits to format")
    #expect((await engine.evaluate("1e1000001+1-1e1000001")).message == "Result lost precision at the calculation limit")
    #expect(BarModel.largeAnswerSummary("1 / " + String(repeating: "9", count: 21_000), digits: 0)?.hasSuffix("characters") == true)
    #expect(MathView.grouped(String(repeating: "1", count: 20_000)).filter(\.isNumber).count == 20_000)
}

@Test func percentChangeAndInfinityRoundTrip() async {
    let engine = Engine()
    for source in ["% change 1e-324→2e-324", "% change 1e-324 -> 2e-324", "% change (1e-325) to (2e-325)"] {
        #expect((await engine.evaluate(source)).tree?.exactCopy(.plain) == "100%")
    }
    #expect((await engine.evaluate("% change (0) to 5")).message == "Percent change needs a nonzero starting value")
    for source in ["∞", "ln(0)"] {
        let exact = await engine.evaluate(source)
        if let copy = exact.tree?.exactCopy(.plain) {
            #expect((await engine.evaluate(copy)).text == exact.text)
        } else { Issue.record("Infinity copy was absent") }
    }
}

@Test func plotDropsOnlyUnusableCurvesAndKeepsSmallNumbers() async throws {
    let engine = Engine()
    for input in ["plot exp(x), x", "plot exp(x), sin(x)", "plot 1/x, exp(x)"] {
        let answer = await engine.evaluate(input)
        guard case .plot(let curves) = answer.tree else { Issue.record("Missing plot for \(input)"); continue }
        #expect(curves.count == 2)
    }
    let combined = await engine.evaluate("plot 10^11, sin(x)")
    guard case .plot(let curves) = combined.tree else { Issue.record("Valid curve was dropped"); return }
    #expect(curves.map(\.label) == ["sin(x)"] && combined.note == "Some values are too large to plot")
    #expect((await engine.evaluate("plot 10^11")).message == "Values too large to plot")
    #expect((await engine.evaluate("plot sin(x), cos(x), tan(x), x, x^2, x^3, 1/x")).message == "Plot up to six functions")
    let tiny = await engine.evaluate("plot 10^-9*sin(x)")
    guard case .plot(let small) = tiny.tree else { Issue.record("Small curve was dropped"); return }
    #expect(small[0].segments.flatMap { $0 }.contains { abs($0.y) > 1e-10 })
}

@Test @MainActor func recentPreservesUnreadableFilesAndKeepsWorkingWithoutWrites() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "recent.json")
    let unreadable = Data(#"{"keepRecent":false,"entries":[{"input":"4+4"}]}"#.utf8)
    try unreadable.write(to: file)
    let model = barWithTestEditor(recentFile: file)
    #expect(!model.keepRecent && !BarModel(recentFile: file).keepRecent)
    #expect(try Data(contentsOf: file.appendingPathExtension("unreadable")) == unreadable)
    #expect(!FileManager.default.fileExists(atPath: file.path))

    model.keepRecent = true
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
    model.input = "rand()"
    await model.waitForEvaluation()
    model.submit()
    #expect(model.input.isEmpty && model.recent.count == 1 && model.recentWarning?.hasPrefix("Couldn’t save Recent") == true)
    let former = try #require(model.recent.first?.text)
    model.input = "rand()"
    await model.waitForEvaluation()
    model.submit()
    #expect(model.recent.count == 1 && model.recent.first?.text != former)
    model.keepRecent = false
    #expect(!model.keepRecent && BarModel(recentFile: file).recent.isEmpty)
    model.clearRecent()
    #expect(model.recent.isEmpty)
}

@Test @MainActor func stringDefaultsUseTheSameBooleanRules() throws {
    let name = "Sangi.edge.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("YES", forKey: "degrees")
    defaults.set("1", forKey: "caretIsXOR")
    defaults.set("NO", forKey: "implicitMultiplication")
    defaults.set("NO", forKey: "showInMenuBar")
    let math = MathOptions(defaults: defaults)
    #expect(math.degrees && math.caretIsXOR && !math.implicitMultiplication)
    #expect(!AppDelegate(defaults: defaults) { _ in false }.showInMenuBar)
}

@Test func decimalRoundsEachComponentIndependently() async {
    var math = MathOptions()
    math.decimalPlaces = 0
    let engine = Engine()
    let vector = await engine.evaluate("[0.4,0.6,10.1]", form: .decimal, math: math)
    #expect(vector.text == "[4E−1  1  10]" && vector.approximate)
    let complex = await engine.evaluate("0.4+0.6i", form: .decimal, math: math)
    #expect(complex.text == "4E−1 + 1i" && complex.approximate)
}

func evaluateInProcess(_ source: String, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: ".build/debug/Sangi")
    process.arguments = ["--eval", source]
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, text)
}

@Test func bundledDefinitionsAreRequiredAndUserDefinitionsAreIgnored() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let definitions = directory.appending(path: "definitions")
    try FileManager.default.createDirectory(at: definitions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let xml = """
        <?xml version="1.0"?>
        <QALCULATE version="4.0.0"><variable><names>r:sangi_local_value</names><value>1000</value></variable></QALCULATE>
        """
    try Data(xml.utf8).write(to: definitions.appending(path: "variables.xml"))

    func evaluate(_ source: String, definitionsPath: String?) throws -> (Int32, String) {
        var environment = ProcessInfo.processInfo.environment
        environment["QALCULATE_USER_DIR"] = directory.path
        environment["QALCULATE_DEFINITIONS_DIR"] = definitionsPath
        return try evaluateInProcess(source, environment: environment)
    }

    let missing = try evaluate("2+2", definitionsPath: directory.path)
    #expect(missing.0 != 0 && missing.1.contains("Sangi's math data is missing. Reinstall Sangi."))
    let local = try evaluate("sangi_local_value+1", definitionsPath: nil)
    #expect(local.0 != 0 && local.1.contains("Unknown name"))
}

@Test func instanceLockReportsTheOtherProcessAndReleasesOnExit() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/python3")
    process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], "a+") as lock:
            fcntl.lockf(lock, fcntl.LOCK_EX)
            print("ready", flush=True)
            sys.stdin.read()
        """, directory.appending(path: "instance.lock").path]
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    defer { try? input.fileHandleForWriting.close() }
    try #require(String(decoding: output.fileHandleForReading.readData(ofLength: 6), as: UTF8.self) == "ready\n")
    guard case .running(let pid) = InstanceLock.acquire(in: directory) else {
        Issue.record("A second process could acquire the lock")
        return
    }
    #expect(pid == process.processIdentifier)
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    if case .owned(let descriptor) = InstanceLock.acquire(in: directory) {
        close(descriptor)
    } else {
        Issue.record("The lock stayed held after exit")
    }
}

@Test func nativeEvaluationHasRoomForDeepExpressions() async {
    let engine = Engine()
    let fraction = String(repeating: "1/(1+", count: 50) + "1" + String(repeating: ")", count: 50)
    let power = String(repeating: "1^", count: 200) + "1"
    let signs = "1" + String(repeating: "-", count: 10_000) + "1"
    let root = String(repeating: "sqrt(", count: 100) + "2" + String(repeating: ")", count: 100)
    for (input, expected) in [(fraction, "20365011074 ∕ 32951280099"), (power, "1"), (signs, "2")] {
        let answer = await engine.evaluate(input)
        #expect(!answer.isError && !answer.stopped && answer.text == expected)
    }
    let nested = await engine.evaluate(root)
    #expect(!nested.isError && !nested.stopped && !nested.text.isEmpty)
}

@Test @MainActor func longInputSkipsPreviewAndEvaluates() async {
    let model = BarModel()
    let spaces = "1+" + String(repeating: " ", count: 100_000) + "1"
    let chain = String(repeating: "1+", count: 50_000) + "1"
    for (input, answer) in [(spaces, "2"), (chain, "50001")] {
        let start = ContinuousClock.now
        model.input = input
        #expect(model.argumentHint == nil && model.suggestions.isEmpty && model.ghost.isEmpty)
        #expect(!InputSyntax(input).hasFormatting)
        #expect(ContinuousClock.now - start < .seconds(1))
        await model.waitForEvaluation()
        #expect(model.answer == answer)
    }
    model.input = "2+2"
    await model.waitForEvaluation()
    #expect(model.answer == "4")
}

@Test func sourceTextFailsBeforeNativeParsing() async {
    let engine = Engine()
    let python = "def area(r):\n    return 3.14 * r ** 2\n"
    let prose = "The quick brown fox jumps over the lazy dog. "
    for source in [String(repeating: python, count: 300),
                   "#!/usr/bin/env python3\nimport math\n" + String(repeating: python, count: 300),
                   "This is a long paste. " + String(repeating: prose, count: 2_000),
                   "1+" + String(repeating: "\u{0301}", count: 10_000)] {
        let answer = await engine.evaluate(source)
        #expect(answer.isError && !answer.stopped && answer.message == "Paste a math expression")
    }
}

@Test func inputGlyphsKeepTheirReading() async {
    let engine = Engine()
    for (source, expected) in [("³√27", "3"), ("⁴√16", "2"), ("∜(16+65)", "3"), ("²√25", "5"),
                               ("1\u{200B}+2", "3"), ("1+2\u{FEFF}", "3"), ("\u{200F}1+2", "3"),
                               ("\u{2066}150\u{2069} + 1", "151"), ("1\u{2028}+2", "3"),
                               ("2∗3", "6"), ("2✕3", "6"), ("90º", "90°"), ("90˚", "90°"), ("5—3", "2"),
                               ("1\r\n+2", "3"), ("1\u{202F}000 + 1", "1001"), ("2³+1", "9")] {
        let answer = await engine.evaluate(source)
        #expect(!answer.isError && answer.text == expected, Comment(rawValue: source))
    }
    for source in ["12\n34 + 1", "12\r\n345 + 1", "12\u{200B}34", "1\u{00AD}2"] {
        let answer = await engine.evaluate(source)
        #expect(answer.message == "Missing operator" && answer.diagnostic?.fix?.replacement == " × ")
    }
}

@Test @MainActor func inputFixRangesAndScopeProductStayAccurate() async throws {
    let model = barWithTestEditor()
    model.input = "   1,5 to "
    await model.waitForEvaluation()
    #expect(model.diagnostic?.range == NSRange(location: 4, length: 1))
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "   1.5 to " && model.answer == "1.5")

    for source in ["𝟐 + 1,5", "a = 𝟐 + 1,5", "e\u{0301} + 1,5", "\u{200B}1,5"] {
        model.input = source
        await model.waitForEvaluation()
        let range = try #require(model.diagnostic?.range)
        #expect((source as NSString).substring(with: range) == ",")
    }
    #expect(MathView.mathItalic("e\u{0301}").unicodeScalars.count == 2)

    model.input = "r = 5"
    await model.waitForEvaluation()
    model.submit()
    model.input = "r"
    await model.waitForEvaluation()
    model.insertVariable("r")
    await model.waitForEvaluation()
    #expect(model.input == "rr" && model.answer == "25" && model.suggestions.isEmpty)
    model.input = "rre"
    await model.waitForEvaluation()
    #expect(model.answer == "25e")
}

@Test func plotsKeepNumericCurveBoundariesAndFunctionCalls() async {
    let engine = Engine()
    for (source, labels) in [
        ("plot x^2, 100x", ["x^2", "100x"]), ("plot x^2, 1000x", ["x^2", "1000x"]),
        ("plot x+1, 2x", ["x+1", "2x"]), ("plot x^2, 2.5x", ["x^2", "2.5x"]),
        ("plot(x^2, 100x)", ["x^2", "100x"]),
        ("plot exp2(x), x", ["exp2(x)", "x"]), ("plot log(x), x", ["log(x)", "x"]),
        ("plot cbrt(x), x", ["cbrt(x)", "x"]), ("plot log2(x), x", ["log2(x)", "x"])
    ] {
        let answer = await engine.evaluate(source)
        guard case .plot(let curves) = answer.tree else { Issue.record("Missing plot for \(source)"); continue }
        #expect(curves.map(\.label) == labels)
    }
}
