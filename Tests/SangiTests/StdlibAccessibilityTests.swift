import Testing
@testable import Sangi

@Test @MainActor func spokenAnswerIncludesDomainAndProof() async {
    let model = BarModel()
    model.input = "(x^2-1)/(x-1)"
    await model.waitForEvaluation()
    #expect(model.spokenAnswer == "x, plus 1, for x not equal to 1")

    model.input = "solve y=m*x+b for x"
    await model.waitForEvaluation()
    #expect(model.spokenAnswer.contains("for m not equal to 0"))
    #expect(model.spokenAnswer.contains("all real values of x if m equals 0 and y equals b"))
    #expect(model.spokenAnswer.contains("no solutions if m equals 0 and y does not equal b"))

    model.input = "1/7 to 2 dp"
    await model.waitForEvaluation()
    #expect(model.spokenAnswer == "approximately 0.14, rounded to 2 decimal places")

    model.input = "pi/6 to degrees"
    await model.waitForEvaluation()
    #expect(model.spokenAnswer.contains("Read as radians"))
}

@Test @MainActor func formAnnouncementIsDebounced() async {
    let (starts, signalStart) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
    var delays = starts.makeAsyncIterator()
    let announcement = FormAnnouncement {
        await withCheckedContinuation { signalStart.yield($0) }
    }
    var spoken: [String] = []
    let first = announcement.schedule { spoken.append("Factored") }
    let firstDelay = await delays.next()
    let second = announcement.schedule { spoken.append("Partial fractions") }
    let secondDelay = await delays.next()
    let third = announcement.schedule { spoken.append("Long division") }
    let thirdDelay = await delays.next()

    firstDelay?.resume()
    secondDelay?.resume()
    await first.value
    await second.value
    #expect(spoken.isEmpty)
    thirdDelay?.resume()
    await third.value
    #expect(spoken == ["Long division"])

    let cancelled = announcement.schedule { spoken.append("Expanded") }
    let cancelledDelay = await delays.next()
    announcement.cancel()
    cancelledDelay?.resume()
    await cancelled.value
    #expect(spoken == ["Long division"])
}

@Test @MainActor func readingContentOnlyWhenDifferent() async {
    let model = BarModel()
    for (source, expected) in [
        ("1/3", nil),
        ("0.1 (6)", nil),
        ("255 in binary", nil),
        ("what is 255 in binary?", "255 in binary"),
        ("convert (x+1)^2 to factored form", "(x+1)^2 as factored"),
        ("0.1(6)", "0.1, then 6 repeating"),
        ("5 in to cm", "5 inches to cm"),
        ("in=1 cm", nil),
        ("sum(in, in, 1, 3) * (5 in)", "sum(in, in, 1, 3) * (5 inches)"),
        ("5 in / 1 in", "5 inches / 1 inches"),
        ("log(100) + log(8, 2)", "log₁₀(100) + log(8, 2)"),
    ] as [(String, String?)] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.readingContent == expected, Comment(rawValue: source))
    }
    model.isComposing = true
    #expect(model.readingContent == nil)
}

@Test @MainActor func everyStatusActionHasAccessibleName() async {
    let model = BarModel()
    #expect(model.statusActionAccessibilityName == nil)
    for (source, name) in [
        ("solve x^2+1=0", "Show complex solutions"),
        ("255 to hexx", "Change to hex"),
    ] {
        model.input = source
        await model.waitForEvaluation()
        #expect(model.statusActionAccessibilityName == name)
    }
    let fix = InputDiagnostic.Fix(label: "Change to", example: "sqrt(4)", spokenExample: "the square root of 4",
                                  range: .init(location: 0, length: 0), replacement: "sqrt(4)")
    #expect(fix.accessibilityName == "Change to the square root of 4")
    #expect(BarModel.stopAccessibilityName == "Stop calculation")
}

@Test @MainActor func helpAccessibilityActionReturnsToExpression() async {
    let model = barWithTestEditor()
    model.input = "42"
    await model.waitForEvaluation()
    model.keyboardFocus = .forms
    model.helpIsOpen = true
    model.useHelpExample("x^2-1 factored")
    await model.waitForEvaluation()
    #expect(!model.helpIsOpen && model.focusedSurface == .input)
    #expect(model.input == "x^2-1 factored" && model.shownForm == .factored)
}
