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
    model.input = "2e-3t+1"
    await model.waitForEvaluation()
    #expect(model.diagnostic?.fixes.first?.label == "Use t as a variable")
}

@Test @MainActor func theToggleBelongsToItsEdit() async {
    let model = barWithTestEditor()
    model.input = "1/2x + 3 1/2"
    await model.waitForEvaluation()
    #expect(model.applyFix())
    await model.waitForEvaluation()
    // The way back outranks the mixed number still in the line.
    #expect(model.input == "(1/2)x + 3 1/2" && model.diagnostic?.message == "Read as (1/2)x")
    model.input = ""
    await model.waitForEvaluation()
    model.input = "(1/2)x + 3 1/2"
    await model.waitForEvaluation()
    #expect(model.diagnostic?.message == "Read as 3 and 1/2")
}

@Test @MainActor func messagesNameWhatToChange() async {
    let model = BarModel()
    let cases = [
        ("3…", "… needs digits after a decimal point"),
        ("255 hex", "Put hex after as, in or to"),
        ("det(hilbert(20))", "Unknown name hilbert"),
        ("det(π(20))", "Expected a rectangular matrix"),
        ("sqrt(3…)", "… needs digits after a decimal point"),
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
    #expect(InputSyntax("e^iπ^2").spoken == "e to the power of i times pi squared")
    // The field's own Reading content says the grouping too.
    #expect(InputSyntax.accessibilityReading("1/2x", spans: [], logReading: nil, isQuantity: false)
        == "fraction 1 over 2 times x, end fraction")
    #expect(InputSyntax.accessibilityReading("(1/2)x", spans: [], logReading: nil, isQuantity: false) == nil)
}

@Test @MainActor func readingsGiveWayToErrorsAndStayOffNearbySyntax() async {
    let model = BarModel()
    let cases: [(String, String?)] = [
        ("1/2x + 1/0", "Division by zero"),
        ("1/2e-3", nil), ("x^1/2x", nil), ("2^3 1/2", nil), ("3 1/2^2", nil), ("e^iπ^2", nil),
        ("1/2e3 + 1/2x", "Read as 1/(2x)"),
    ]
    for (input, message) in cases {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.status.map { String($0.text.characters) } == message, "\(input)")
    }
}

@Test @MainActor func formWarningsOutrankReadingsAndTheirFixes() async {
    let model = barWithTestEditor()
    for (input, warning) in [("3 1/3 as binary", "No terminating base-2 representation"), ("1/2x as hex", "Hex needs a whole number")] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.status == .warning(AttributedString(warning)), "\(input)")
        #expect(!model.applyFix() && model.input == input, "\(input)")
    }
    for input in ["x^ 1/2x", "x**1/2x", "3 1/2 ^2"] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.diagnostic?.isReading != true, "\(input)")
    }
}

@Test @MainActor func theFieldSaysTheGroupingBeforeAndAfterAFix() async {
    let model = barWithTestEditor()
    for (input, before) in [("1/2x", "fraction 1 over 2 times x, end fraction"), ("e^iπ", "e to the power of i times pi")] {
        model.input = input
        await model.waitForEvaluation()
        #expect(model.readingContent == before, "\(input)")
        #expect(model.applyFix())
        await model.waitForEvaluation()
        #expect(model.readingContent == nil, "\(input)")
    }
    model.math.caretIsXOR = true
    model.input = "3^2 + 1/2x"
    await model.waitForEvaluation()
    #expect(model.readingContent?.contains("power") != true)
}

@Test @MainActor func aSettingChangeDropsTheWayBack() async {
    let model = barWithTestEditor()
    model.input = "sin 30"
    await model.waitForEvaluation()
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.input == "sin 30°" && model.status == .info(AttributedString("Read as sin 30°")))
    model.math.degrees = true
    await model.waitForEvaluation()
    #expect(model.status == nil)
    model.math.degrees = false
}
