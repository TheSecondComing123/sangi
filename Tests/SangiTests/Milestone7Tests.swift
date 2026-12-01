import AppKit
import SwiftUI
import Testing
@testable import Sangi

@Test(arguments: [
    ("[\"+\",[\"*\",[\"n\",\"2\"],[\"f\",\"sqrt\",[\"n\",\"2\"]]],[\"n\",\"1 ∕ 3\"]]", "2 times the square root of 2, plus one third"),
    ("[\"^\",[\"v\",\"x\"],[\"n\",\"2\"]]", "x squared"),
    ("[\"f\",\"∫\",[\"n\",\"0\"],[\"n\",\"1\"],[\"^\",[\"v\",\"x\"],[\"n\",\"2\"]],[\"v\",\"x\"]]",
     "the integral from 0 to 1 of x squared, with respect to x"),
    ("[\"[\",[\"[\",[\"n\",\"1\"],[\"n\",\"2\"]],[\"[\",[\"n\",\"3\"],[\"n\",\"4\"]]]", "2 by 2 matrix: row 1: 1, 2. Row 2: 3, 4."),
    ("[\"[\",[\"n\",\"1\"],[\"n\",\"2\"],[\"n\",\"3\"]]", "1, 2 and 3"),
    ("[\"solutions\",\"x\",true,[\"n\",\"0.739\"]]", "x approximately 0.739"),
    ("[\"+\",[\"v\",\"x\"],[\"n\",\"−1\"]]", "x minus 1"),
    ("[\"n\",\"−2E−5\"]", "minus 2 times ten to the power of minus 5"),
    ("[\"n\",\"0.¯3\"]", "0.3 repeating"),
    ("[\"n\",\"1.3¯8\"]", "1.3, then 8 repeating"),
    ("[\"n\",\"1.08¯3\"]", "1.08, then 3 repeating")
])
@MainActor func spokenMath(_ json: String, _ expected: String) {
    #expect(MathNode(json: json)?.spoken == expected)
}

@Test @MainActor func washiContrast() throws {
    let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
    typealias RGB = [Double]
    func rgb(_ color: Color, over backing: RGB) throws -> RGB {
        let resolved = try #require(NSColor(color).usingColorSpace(.sRGB))
        let alpha = Double(resolved.alphaComponent)
        return zip([resolved.redComponent, resolved.greenComponent, resolved.blueComponent], backing)
            .map { Double($0) * alpha + $1 * (1 - alpha) }
    }
    func luminance(_ rgb: RGB) -> Double {
        zip(rgb, [0.2126, 0.7152, 0.0722]).reduce(0) { partial, channel in
            let (value, weight) = channel
            return partial + weight * (value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4))
        }
    }
    let body: [(String, Color)] = [
        ("ink", Theme.ink), ("ink2", Theme.ink2), ("ink3", Theme.ink3), ("function", Theme.fnc),
        ("error text", Theme.redText), ("warning", Theme.warn)
    ]
    var selectionFills: [RGB] = []
    for name in appearances {
        let appearance = try #require(NSAppearance(named: name))
        var check: Result<Void, any Error> = .success(())
        appearance.performAsCurrentDrawingAppearance {
            #if DEBUG
            Thread.current.threadDictionary[Theme.testAppearanceKey] = name.rawValue
            defer { Thread.current.threadDictionary.removeObject(forKey: Theme.testAppearanceKey) }
            #endif
            check = Result {
                // The translucent bar sits over regular material. Use middle grey as a reference backing.
                let backing: RGB = [0.5, 0.5, 0.5]
                let paper = try rgb(Theme.paper, over: backing)
                let solid = try rgb(Theme.paperSolid, over: backing)
                let pick = try rgb(Theme.pick, over: solid)
                selectionFills.append(pick)
                @MainActor func expect(_ label: String, _ ink: Color, over fill: RGB, minimum: Double = 4.5) throws {
                    let a = luminance(try rgb(ink, over: fill)), b = luminance(fill)
                    let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                    #expect(ratio >= minimum, "\(name.rawValue) \(label): \(ratio)")
                }
                for (fillName, fill) in [("paper", paper), ("paperSolid", solid)] {
                    for (inkName, ink) in body { try expect("\(inkName) on \(fillName)", ink, over: fill) }
                    let track = try rgb(Theme.wash, over: fill)
                    try expect("unselected label on wash over \(fillName)", Theme.ink3, over: track)
                    try expect("pending label on wash over \(fillName)", Theme.pendingLabel, over: track)
                    try expect("slot and filler on \(fillName)", Theme.ink3, over: fill)
                    try expect("accent on \(fillName)", Theme.accent, over: fill, minimum: 3)
                    try expect("error glyph on \(fillName)", Theme.red, over: fill, minimum: 3)
                }
                for (inkName, ink) in body.prefix(2) { try expect("\(inkName) on pick", ink, over: pick) }
                try expect("function on pick", Theme.fnc, over: pick)
                try expect("ink on segment", Theme.ink, over: rgb(Theme.seg, over: solid))
                for (label, fill) in [("Settings paper", Theme.settingsPaper), ("Settings card", Theme.settingsCard)] {
                    let fill = try rgb(fill, over: backing)
                    for (inkName, ink) in [("ink", Theme.ink), ("ink3", Theme.ink3), ("warning", Theme.warn)] {
                        try expect("\(inkName) on \(label)", ink, over: fill)
                    }
                    try expect("accent on \(label)", Theme.accent, over: fill, minimum: 3)
                }
            }
        }
        try check.get()
    }
    #expect(Set(selectionFills).count == 4, Comment(rawValue: String(describing: selectionFills)))
}

private func goldenRows() throws -> [Substring] {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Golden/answers.tsv")
    return try String(contentsOf: fixture, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
}

@Test func everyLibraryExampleHasGoldenRow() throws {
    var exactExamples = Set<String>()
    for line in try goldenRows() {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        try #require(fields.count == 3)
        if fields[1] == "exact", !fields[2].isEmpty, !fields[2].hasPrefix("! ") {
            exactExamples.insert(String(fields[0]))
        }
    }
    for entry in LibraryEntry.entries + LibraryEntry.inverseOverloads where entry.shipped {
        #expect(exactExamples.contains(entry.example), "Missing successful Exact golden row for \(entry.template): \(entry.example)")
    }
}

@Test func goldenAnswers() async throws {
    let engine = Engine()
    for (index, line) in try goldenRows().enumerated() {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        try #require(fields.count == 3, "answers.tsv row \(index + 1)")
        let input = String(fields[0]), expected = String(fields[2])
        let form = try #require(AnswerForm(idOrLegacyAlias: String(fields[1])))
        let answer = await engine.evaluate(input, form: form.isCode ? .exact : form)
        let shown = switch form {
        case .latex: answer.tree?.latex
        case .code: answer.tree?.code(.python)
        default: answer.text
        }
        if expected.hasPrefix("! ") {
            let status = answer.message.flatMap { Status.from($0, isError: answer.isError, input: input) }
            #expect(status != nil && status.map { String($0.text.characters) } == String(expected.dropFirst(2)), "\(input): \(answer.message ?? "")")
        } else {
            #expect(!answer.isError && shown == expected, "\(input) [\(form.title)] → \(shown ?? "")")
        }
    }
}

@Test(arguments: [
    ("factor(x^2+2x+1)", "open parenthesis, x, plus 1, close parenthesis squared"),
    ("factor(x^3-x)", "open parenthesis, x minus 1, close parenthesis times open parenthesis, x, plus 1, close parenthesis times x"),
    ("3 m", "3 metres"),
    ("77 °F", "77 degrees Fahrenheit"),
    ("% change from 80 to 100", "25 percent"),
    ("x^2=2", "x equals minus the square root of 2 or the square root of 2"),
    ("ceil(x)=2", "1 less than x less than or equal to 2")
])
@MainActor func spokenEngineAnswers(_ input: String, _ speech: String) async {
    let answer = await Engine().evaluate(input)
    #expect(answer.spoken == speech)
}

@Test @MainActor func spokenInputReadsCallsAndOperators() {
    #expect(InputSyntax("cbrt(27)").spoken == "the cube root of 27")
    #expect(InputSyntax("limit(sin(x)/x, x, 0)").spoken.hasPrefix("limit of "))
    #expect(InputSyntax("x ≥ 1E20").spoken == "x greater than or equal to 1 times ten to the power of 20")
    #expect(InputSyntax("x > 3").spoken == "x greater than 3")
    #expect(InputSyntax("x ≠ 3").spoken == "x not equal to 3")
    #expect(InputSyntax("abs(x)").spoken == "the absolute value of x")
    #expect(InputSyntax("2*(x+1)").spoken.contains("times open parenthesis") == false)
    #expect(InputSyntax("3 m").spoken == "3 metres")
    #expect(InputSyntax("25 ° C to ° F").spoken == "25 degrees Celsius to degrees Fahrenheit")
    #expect(InputSyntax("5 km/h").spoken == "5 kilometres per hour")
}

@Test @MainActor func exactIntervalsAndQuantitiesCopyTheirMeaning() async throws {
    let engine = Engine()
    let round = await engine.evaluate("round(x,1)=2")
    #expect(round.tree?.latex == #"\frac{39}{20} \le x < \frac{41}{20}"#)
    #expect((await engine.evaluate("round(x,1)=2", form: .decimal)).text == "1.95 ≤ x < 2.05")
    for source in ["% change 80 to 100", "% change from 80 kg to 100000 g", "percent change (1/2) to (5/8)"] {
        let answer = await engine.evaluate(source)
        #expect(answer.tree?.exactCopy(.plain) == "25%", "\(source)")
    }
    #expect((await engine.evaluate("-5 m")).tree?.code(.python) == nil)
    #expect((await engine.evaluate("10 kg to lb", form: .decimal)).text == "22.0462262185 lb")
    #expect((await engine.evaluate("1 in to cm")).tree?.exactCopy(.plain) == "2.54 cm")
    let eigenvalues = await engine.evaluate("eig([2 1;1 2])")
    #expect(!eigenvalues.approximate && Set(eigenvalues.text.filter(\.isNumber)) == Set("13"))
}
