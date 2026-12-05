import Foundation
import SwiftUI
import Testing
@testable import Sangi

@MainActor
func barWithTestEditor(recentFile: URL? = nil) -> BarModel {
    let model = BarModel(recentFile: recentFile)
    model.editField = { [weak model] range, replacement, beforeEdit in
        guard let model else { return false }
        let range = range ?? NSRange(location: model.input.utf16.count, length: 0)
        guard let bounds = Range(range, in: model.input), model.input[bounds] != replacement, beforeEdit(range) else { return false }
        model.input.replaceSubrange(bounds, with: replacement)
        model.inputSelection = TextSelection(insertionPoint: String.Index(utf16Offset: range.location + replacement.utf16.count, in: model.input))
        return true
    }
    return model
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while !condition() {
        guard clock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@Test @MainActor func rapidFormChangesKeepCopyInSync() async throws {
    let model = BarModel()
    model.input = "255"
    model.evaluate()
    try #require(await waitUntil { model.answer == "255" })
    #expect(model.cycleForm(by: 1))
    #expect(model.shownForm == .exact && model.copyText == "255")
    #expect(model.cycleForm(by: 1))
    try #require(await waitUntil { model.shownForm == .binary })
    #expect(model.copyText == model.answer)
    model.input = "2+2 to exact"
    #expect(model.copyText == nil)
    model.evaluate()
    try #require(await waitUntil { model.answer == "4" && model.shownForm == .exact })
}

@Test @MainActor func switchingFormsPreservesSampledValues() async throws {
    let model = BarModel()
    model.input = "rand(10^12)"
    model.evaluate()
    try #require(await waitUntil { model.forms.contains(.hex) })
    let integer = try #require(Int(model.answer))
    model.select(.hex)
    try #require(await waitUntil { model.shownForm == .hex })
    #expect(model.copyText == "0x" + String(integer, radix: 16, uppercase: true))

    model.input = "rand()"
    model.evaluate()
    try #require(await waitUntil { model.copyText != nil })
    #expect(!model.forms.contains(.decimal))
}

@Test @MainActor func typedFormsAndScientificEligibility() async throws {
    let model = BarModel()
    model.input = "255 to hex"
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .hex })

    model.input = "255"
    model.evaluate()
    try #require(await waitUntil { model.answer == "255" })
    #expect(model.shownForm == .exact)
    #expect(model.forms == AnswerForm.integer)

    model.input = "255 as python"
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .code })
    #expect(model.copyText == "255")

    model.input = "5 to scientific"
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .scientific })
    #expect(model.moreForms.contains(.scientific))

    model.input = "10^15 to scientific"
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .scientific && model.answer.contains("E15") })
    #expect(!model.approximate)
}

@Test @MainActor func stopWhileChangingToFactors() async throws {
    let model = BarModel()
    model.measureCardHeight = { 116 }
    model.input = "2^127-1"
    await model.waitForEvaluation()
    let original = model.copyText
    let hold = FlintHold(1)
    defer { hold.release() }
    model.heldFormWork = (.factors, hold)
    model.select(.factors)
    try #require(await hold.reached())
    await model.waitForProgress()
    #expect(model.status == .workingForm("Factored"))
    #expect(model.held == nil && model.progressCardHeight == 116)
    model.codeLanguage = .swift
    #expect(model.status == .workingForm("Factored"))
    #expect(model.stop())
    #expect(model.status == .stopped("Stopped") && model.copyText == original)
    #expect(model.progressCardHeight == nil)

    model.input = "3"
    await model.waitForEvaluation()
    #expect(model.answer == "3" && model.status == nil)
    hold.release()
    #expect(await hold.reached(finished: true))
}

@Test @MainActor func copyRepeatingDecimal() async throws {
    let model = BarModel()
    model.input = "1/3 to decimal"
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .decimal })
    #expect(model.copyText == "0.(3)")

    model.input = "(1/3) cm to decimal"
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .decimal })
    #expect(model.copyText == "0.(3) cm")

    model.input = "\"x¯3\""
    model.evaluate()
    try #require(await waitUntil { model.shownForm == .exact && model.answer.contains("¯") })
    #expect(model.copyText == model.answer)
}

@Test func pythonExportRejectsUnsupportedDisplayNodes() {
    #expect(MathNode.text("x = 2 || x = −2").code(.python) == nil)
    #expect(MathNode.multiply([.number("5"), .unit("cm")]).code(.python) == nil)
    #expect(MathNode.function("sec", [.variable("x")]).code(.python) == nil)
    #expect(MathNode.divide(.number("1"), .number("2")).code(.python) == #"__import__("fractions").Fraction(1, 2)"#)
}

@Test(arguments: [("-360", "24 divisors"), ("-13", "2 divisors")])
@MainActor func factorNotes(_ input: String, _ note: String) async throws {
    let model = BarModel()
    model.input = input
    model.select(.factors)
    try #require(await waitUntil { model.shownForm == .factors })
    #expect(model.note == note)
}

@Test @MainActor func recentRoundTripStoresShownAnswerAndRemovals() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "recent.json")
    let model = barWithTestEditor(recentFile: file)
    #expect(model.keepRecent)
    model.input = "sqrt(8) + 1/3"
    model.select(.decimal)
    try #require(await waitUntil { model.shownForm == .decimal })
    #expect(model.approximate)
    model.submit()
    #expect(model.input.isEmpty && model.answer.isEmpty)

    let reopened = BarModel(recentFile: file)
    let entry = try #require(reopened.recent.first)
    #expect(entry.id == model.recent.first?.id)
    #expect(entry.input == "sqrt(8) + 1/3")
    #expect(entry.text == model.recent.first?.text)
    #expect(entry.approximate)   // Recent keeps what was shown: the Decimal form
    #expect(entry.text == "3.1617604581")

    reopened.keepRecent = false
    let off = barWithTestEditor(recentFile: file)
    #expect(!off.keepRecent && off.recent.count == 1)
    off.input = "6*7"
    off.evaluate()
    off.submit()
    try #require(await waitUntil { off.input.isEmpty })
    #expect(off.recent.count == 1)

    #expect(off.moveRecent(by: 1))
    #expect(off.removeChosenRecent())
    #expect(off.chosenRecent == nil)
    #expect(BarModel(recentFile: file).recent.isEmpty)
}

@Test @MainActor func recentCapsEntriesAndDeduplicatesOnlyTheNewestLine() async throws {
    let model = barWithTestEditor()
    for number in 0...BarModel.recentLimit {
        model.input = "\(number)"
        model.submit()
        await model.waitForEvaluation()
        try #require(model.input.isEmpty, "Submitting \(number) failed")
    }
    #expect(model.recent.count == BarModel.recentLimit)
    #expect(model.recent.last?.input == "1")
    let newest = try #require(model.recent.first)
    model.reuse(newest)
    model.submit()
    await model.waitForEvaluation()
    try #require(model.input.isEmpty)
    #expect(model.recent.first?.id == newest.id)
    #expect(model.recent.last?.input == "1")

    model.input = "499"
    model.submit()
    await model.waitForEvaluation()
    try #require(model.input.isEmpty)
    #expect(model.recent.prefix(3).map(\.input) == ["499", "500", "499"])
}

@Test @MainActor func recentRejectsErrorsAndUsesOnlyTheCurrentEvaluation() async throws {
    let model = barWithTestEditor()
    model.input = "6*7"
    model.evaluate()
    try #require(await waitUntil { model.answer == "42" })

    model.input = "1/0"
    model.submit()  // Return can arrive before the view delivers its edit callback.
    model.evaluate()
    try #require(await waitUntil { model.status?.isError == true })
    #expect(model.input == "1/0" && model.recent.isEmpty)

    model.input = "1/3"
    model.submit()
    model.evaluate()
    try #require(await waitUntil { model.input.isEmpty })
    #expect(model.recent.first?.tree?.latex == "\\frac{1}{3}")

    model.input = "2+2"
    model.evaluate()
    model.submit()
    model.input = "3+3"
    model.evaluate()
    try #require(await waitUntil { model.answer == "6" })
    #expect(model.input == "3+3" && model.recent.map(\.input) == ["1/3"])
}

@Test @MainActor func recentSelectionAndEscape() async throws {
    let model = barWithTestEditor()
    await model.loadExamples()
    #expect(model.recent.isEmpty && model.recentRows.count == 6)
    #expect(model.recentRows.allSatisfy { !$0.text.isEmpty && $0.tree != nil })
    #expect(model.recentRows[1].approximate)
    #expect(model.chosenRecent == nil)
    model.submit()
    #expect(model.input.isEmpty)

    var closed = false
    #expect(model.moveRecent(by: -1))
    #expect(model.chosenRecent?.input == "0.375 as a fraction")
    #expect(!model.removeChosenRecent())
    #expect(model.moveRecent(by: 1))
    #expect(model.recentSelection == 5)
    model.escape { closed = true }
    #expect(model.chosenRecent == nil && !closed)
    #expect(model.moveRecent(by: 1))
    #expect(model.recentSelection == 0)
    model.submit()
    #expect(model.input == "sqrt(8) + 1/3" && model.chosenRecent == nil)
    #expect(!model.moveRecent(by: 1))
    model.escape { closed = true }
    #expect(model.input.isEmpty && !closed)
    model.escape { closed = true }
    #expect(closed)

    for input in ["2+2", "3+3", "4+4"] {
        model.input = input
        model.evaluate()
        model.submit()
        try #require(await waitUntil { model.input.isEmpty })
    }
    #expect(model.moveRecent(by: 1))
    #expect(model.moveRecent(by: 1))
    #expect(model.chosenRecent?.input == "3+3")
    #expect(model.removeChosenRecent())
    #expect(model.chosenRecent?.input == "2+2")
    #expect(model.recent.map(\.input) == ["4+4", "2+2"])
    model.clearRecent()
    #expect(model.recent.isEmpty && model.chosenRecent == nil)
    #expect(model.recentRows.count == 6)
}

@Test @MainActor func sanityFormsAndScope() async throws {
    let model = barWithTestEditor()
    model.input = "s = 4"
    await model.waitForEvaluation()
    model.submit()
    #expect(model.variables.map(\.name) == ["s"])

    for (input, value) in [("s", "4"), ("2s", "8"), ("100 m/s", "100 m ∕ s")] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.answer == value)
    }
    #expect(!model.forms.contains(.code) && !model.forms.contains(.decimal))

    for (input, form, value) in [
        ("360 to factors", AnswerForm.factors, "2³ ⋅ 3² ⋅ 5"),
        ("255 in hex", .hex, "0xFF"),
        ("255 as binary", .binary, "0b11111111"),
        ("255 to decimal", .decimal, "255"),
        ("5 m to decimal", .decimal, "5 m"),
        ("255 to oct", .octal, "0o377"),
        ("255 to hex as code", .exact, "255"),
        ("0.000001234 to sci", .scientific, "1.234E−6"),
    ] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.shownForm == form)
        #expect(model.copyText == value)
    }

    model.input = "solve x^2=4"
    await model.waitForEvaluation()
    #expect(model.forms == [.exact, .decimal, .latex])

    model.input = "1/0 + x"
    await model.waitForEvaluation()
    #expect(model.status?.isError == true)
    #expect(model.answer == "x = ±2")

    model.input = "sin = 3"
    await model.waitForEvaluation()
    #expect(model.status?.isError == true && model.status.map { String($0.text.characters) } == "sin is a function")
    #expect(model.diagnostic?.range == NSRange(location: 0, length: 3))
}

@Test(arguments: [
    ("1/0 + x", "Division by zero", "0"),
    ("5 km to -m", "Convert to a unit, not an amount", "-"),
    ("5 km to c", "c isn’t a unit", "c"),
    ("70 in to ft+in", "Convert to one unit", "in"),
    ("hex", "hex needs a value", "hex"),
])
@MainActor func errorsSettleOnAFreshBar(_ input: String, _ message: String, _ wave: String) async {
    let model = barWithTestEditor()
    model.input = input
    await model.waitForEvaluation()
    #expect(!model.isUnfinished && model.status?.isError == true)
    #expect(model.status.map { String($0.text.characters) } == message)
    #expect(model.diagnostic?.range.map { (input as NSString).substring(with: $0) } == wave)
    #expect(model.answer.isEmpty)
    model.submit()
    #expect(model.input == input && model.recent.isEmpty)
}

@Test @MainActor func messagesUseTheTypedConversionSource() async {
    let model = barWithTestEditor()
    model.input = "x = 5"
    await model.waitForEvaluation()
    model.submit()
    for (input, source) in [("x to m", "x"), ("1 1/2 to ft", "1 1/2"), ("1,000 to ft", "1,000")] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.status.map { String($0.text.characters) } == source + " has no unit")
        #expect(model.diagnostic?.range.map { (input as NSString).substring(with: $0) } == source)
    }
}

@Test(arguments: [
    ("x to sci", AnswerForm.exact, "Scientific needs a real number"),
    ("pi to sci", .scientific, "3.142E0"),
    ("x+1 = 256 to hex", .exact, "Hex needs a plain number"),
    ("[255, 16] to hex", .exact, "Hex needs a plain number"),
    ("5 km to hex", .exact, "Hex needs a plain number"),
])
@MainActor func formsExplainUnavailableFormats(_ input: String, _ form: AnswerForm, _ expected: String) async {
    let model = BarModel()
    model.input = input
    await model.waitForEvaluation()
    #expect(model.shownForm == form)
    #expect((model.status.map { String($0.text.characters) } ?? model.answer) == expected)
}

@Test @MainActor func resizeHoldKeepsOnlyTheLargeAnswerSummaryAndReleasesOnRejectedPaste() async {
    let model = barWithTestEditor()
    model.input = "10^30000"
    await model.waitForEvaluation()
    let summary = model.answerTooLarge
    #expect(summary != nil)

    model.input = "2+2"
    #expect(model.held?.answer == summary && model.held?.tree == nil && model.held?.long == nil)
    model.rejectPaste("Pasted matrix rows have different lengths")
    #expect(model.held == nil && model.status?.isError == true && model.copyText == nil)
}

@Test @MainActor func returnStillSubmitsEvaluatedHintsButNeverArmsADraft() async {
    let model = barWithTestEditor()
    model.input = "co"
    await model.waitForEvaluation()
    model.submit()
    model.escape { Issue.record("Esc closed an open draft") }
    await model.waitForEvaluation()
    #expect(model.input == "co" && model.recent.isEmpty)

    model.input = "sqrt(4"
    await model.waitForEvaluation()
    #expect(model.argumentHint != nil && model.answer == "2")
    model.submit()
    await model.waitForEvaluation()
    #expect(model.input.isEmpty && model.recent.first?.text == "2")
}

@Test @MainActor func warningDelayDoesNotHoldAnObsoleteAnswer() async throws {
    let model = barWithTestEditor()
    model.input = "10/2"
    await model.waitForEvaluation()
    model.input = "10/"
    try #require(await waitUntil { model.answer == "10" })
    #expect(model.held == nil && model.shown.answer == "10" && model.copyText == "10")
    await model.waitForEvaluation()
    #expect(model.status.map { String($0.text.characters) } == "Ignored the extra /")
}
