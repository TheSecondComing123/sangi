import Foundation
import Testing
@testable import Sangi

@Test @MainActor func readingsSayTheGroupingAndOfferTheOther() async {
    let model = BarModel()
    let cases = [
        ("1/2x", "Read as 1/(2x)", "Use", "(1/2)x"),
        ("3 1/2", "Read as 3 and 1/2", "Use", "3 × 1/2"),
        ("e^iπ", "Read as (e^i)π", "Change to", "e^(iπ)"),
        ("sin -30", "In radians", "Change to", "sin(-30°)"),
        // The earliest reading in the line is the one said.
        ("3 1/2 + 1/2x", "Read as 3 and 1/2", "Use", "3 × 1/2"),
        ("1/2x + 3 1/2", "Read as 1/(2x)", "Use", "(1/2)x"),
    ]
    for (input, message, label, replacement) in cases {
        model.input = input
        await model.waitForEvaluation()
        let fix = model.diagnostic?.fixes.first
        #expect(model.diagnostic?.message == message && model.diagnostic?.isReading == true, "\(input)")
        #expect(fix?.label == label && fix?.replacement == replacement, "\(input)")
    }
    model.input = "sin 30"
    await model.waitForEvaluation()
    #expect(model.status == .warning(AttributedString("In radians")))
    model.input = "1/2x"
    await model.waitForEvaluation()
    #expect(model.status == .info(AttributedString("Read as 1/(2x)")))
    #expect(model.nextKeyboardFocus(from: .input, by: 1) != .readings)

    for input in ["3 1/2x", "x/2y", "1/2e3", "1/2 x", "2*t+1"] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.diagnostic?.isReading != true, "\(input)")
    }
}

@Test @MainActor func applyingAReadingTogglesBack() async {
    let model = barWithTestEditor()
    model.input = "1/2x"
    await model.waitForEvaluation()
    #expect(!model.applyFix(1))
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "(1/2)x" && model.answer == "x ∕ 2")
    #expect(model.status == .info(AttributedString("Read as (1/2)x")))
    #expect(model.diagnostic?.fixes.first?.example == "1/(2x)")
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "1/2x" && model.status == .info(AttributedString("Read as 1/(2x)")))

    model.input = "sin -30"
    await model.waitForEvaluation()
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "sin(-30°)" && model.answer == "−1 ∕ 2")
}

@Test @MainActor func unitLettersOfferAVariable() async {
    let model = barWithTestEditor()
    model.input = "2t + 1"
    await model.waitForEvaluation()
    #expect(model.diagnostic?.fixes.first?.label == "Use t as a variable")
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "2*t + 1" && model.answer == "2t + 1")
}

@Test @MainActor func messagesNameWhatToChange() async {
    let model = BarModel()
    let cases = [
        ("3…", "… needs digits after a decimal point"),
        ("255 hex", "Put hex after as, in or to"),
        ("det(hilbert(20))", "Unknown name hilbert"),
    ]
    for (input, message) in cases {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.status?.isError == true && model.status.map { String($0.text.characters) } == message, "\(input)")
    }
}

@Test @MainActor func typesetGroupingMatchesTheEngine() {
    #expect(InputSyntax("1/2x").spoken == "fraction 1 over 2 times x, end fraction")
    #expect(InputSyntax("e^iπ").spoken == "e to the power of i times pi")
    #expect(InputSyntax("3 1/2").spoken == "3 one half")
    #expect(!InputSyntax("3 1/2x").spoken.contains("2 times x"))
}
