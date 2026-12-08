import AppKit
import CQalc
import Foundation
import Synchronization
import Testing
@testable import Sangi

private let trigger = "x/(x^2+5x+6)-2/(x^2+4x+4)"
private let combinedCopy = "(x^2 - 6)/((x + 2)^2*(x + 3))"

@MainActor
private func requestHeldAlternate(_ model: BarModel, hold: FlintHold) async throws {
    model.heldFormWork = (.partialFractions, hold)
    model.select(.partialFractions)
    try #require(await hold.reached())
}

@Test func formsReadMetadataWithoutNativeJobs() async {
    let calls = Mutex(0)
    let engine = Engine(observeNative: { _ in calls.withLock { $0 += 1 } })
    for source in ["360", trigger, "(x^4+5x^3+6x^2)/(x^2-1)", "[1/3,2/5;3/7,4/11]"] {
        let answer = await engine.evaluate(source, captureValue: true, canonical: true)
        #expect(!answer.text.isEmpty && !answer.isError)
        let calculatorCalls = calls.withLock { $0 }
        let flintJobs = qalc_flint_started()
        for _ in 0..<101 {
            let code = Resolver.availableCode(for: answer, language: .python)
            #expect(!Resolver.offers(for: answer, code: code).row.isEmpty)
        }
        #expect(calls.withLock { $0 } == calculatorCalls)
        #expect(qalc_flint_started() == flintJobs)
    }
}

@Test @MainActor func lateAlternateCannotPublishAfterNewInput() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    model.input = "2+3"
    await model.waitForEvaluation()
    #expect(model.answer == "5" && model.copyText == "5")
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(model.answer == "5" && model.status == nil && model.pendingForm == nil)
}

@Test @MainActor func staleCompletionCannotPublish() async throws {
    let model = barWithTestEditor()
    model.input = "k=1"
    await model.waitForEvaluation()
    model.submit()
    let source = "k*(" + trigger + ")"
    model.input = source
    await model.waitForEvaluation()
    let old = try #require(model.copyText)

    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    model.input = "k=3"
    await model.waitForEvaluation()
    model.submit()
    model.input = source
    await model.waitForEvaluation()
    #expect(model.variables.first?.answer.text == "3")
    let current = try #require(model.copyText)
    #expect(current != old)
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(model.copyText == current && model.pendingForm == nil && model.status == nil)
}

@Test @MainActor func stopPreservesLastGoodView() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let before = (model.answer, model.tree, model.forms, model.note, model.copyText)
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    await model.waitForProgress()
    #expect(model.statusActionAccessibilityName == "Stop calculation")
    #expect(model.stop())
    #expect(model.status == .stopped("Stopped") && model.pendingForm == nil)
    hold.release()
    try #require(await hold.reached(finished: true))
    await model.waitForEvaluation()
    #expect((model.answer, model.tree, model.forms, model.note, model.copyText) == before)
    #expect(model.shownForm == .combined)
}

@Test @MainActor func keepGoingResumesOnlyMatchingRequest() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    hold.expire()
    await model.waitForEvaluation()
    #expect(model.statusAction == "Keep going" && model.canKeepGoing)
    #expect(model.statusActionAccessibilityName == "Keep going")
    #expect(model.shownForm == .combined && model.copyText == combinedCopy)
    model.math.decimalPlaces = 3
    #expect(model.statusAction == "Keep going")
    hold.release()
    try #require(await hold.reached(finished: true))
    let jobs = qalc_flint_started()
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.shownForm == .partialFractions && model.status == nil)
    #expect(qalc_flint_started() == jobs)

    let next = FlintHold(1)
    defer { next.release() }
    model.select(.combined)
    await model.waitForEvaluation()
    try await requestHeldAlternate(model, hold: next)
    next.expire()
    await model.waitForEvaluation()
    model.math.degrees.toggle()
    #expect(model.statusAction == "Retry" && !model.canKeepGoing)
    #expect(model.statusActionAccessibilityName == "Retry")
    next.release()
    try #require(await next.reached(finished: true))
    let previous = qalc_flint_started()
    #expect(model.applyFix())
    await model.waitForEvaluation()
    #expect(model.shownForm == .partialFractions && model.status == nil)
    #expect(qalc_flint_started() > previous)
}

@Test func precisionRestoresAfterCancellationAndTimeout() async throws {
    let engine = Engine()
    let standard = await engine.evaluate("sin(1)").text
    var highPrecision = MathOptions()
    highPrecision.decimalPlaces = 30
    let options = highPrecision

    for timeout in [false, true] {
        let hold = FlintHold(1)
        defer { hold.release() }
        let pending = Task { await engine.evaluate("isprime(2^127-1)", form: .decimal, math: options, hold: hold) }
        try #require(await hold.reached())
        #expect(await engine.evaluate("sin(1)").text == standard)
        if timeout { hold.expire() } else { pending.cancel() }
        let answer = await pending.value
        #expect(answer.stopped)
        if timeout { #expect(answer.nativeStatus == QALC_STATUS_TIMEOUT) }
        #expect(await engine.evaluate("sin(1)").text == standard)
        hold.release()
        try #require(await hold.reached(finished: true))
    }
}

@Test @MainActor func oversizeInputsRejectedBeforeDispatch() async {
    let engine = Engine()
    let size = EvaluationInput.maxBytes
    let inputLimit = "2" + String(repeating: " ", count: size - 1)
    #expect(await engine.evaluate(inputLimit).text == "2")
    #expect(await engine.evaluate(inputLimit + " ").nativeStatus == QALC_STATUS_SIZE_LIMIT)
    #expect(BarModel.largeAnswerSummary(String(repeating: "1", count: 20_000), digits: 20_000) == nil)
    #expect(BarModel.largeAnswerSummary(String(repeating: "1", count: 20_001), digits: 20_001) != nil)

    let polynomial = { (name: String) in "(1+" + (1...15).map { "\(name)^\($0)" }.joined(separator: "+") + ")" }
    let terms = polynomial("x") + "*" + polynomial("y")
    let dataset = { (count: Int) in "[" + Array(repeating: "1", count: count).joined(separator: ",") + "]" }
    let matrix = { (count: Int) in
        "[" + (0..<count).map { row in
            (0..<count).map { $0 == row ? "1" : "0" }.joined(separator: ",")
        }.joined(separator: ";") + "]"
    }
    let depth = { (layers: Int) in (0..<layers).reduce("x^2") { source, _ in "(x+\(source))^1" } }
    let probes = [
        ("expand(x^2" + String(repeating: "+x", count: 508) + ")",
         "expand(x^2" + String(repeating: "+x", count: 509) + ")"),
        ("expand(\(depth(23)))", "expand(\(depth(24)))"),
        ("expand((x+1)^128)", "expand((x+1)^129)"),
        ("expand(\(terms))", "expand(\(terms)+z^2)"),
        ("expand((w+x+y+z)^2)", "expand((v+w+x+y+z)^2)"),
        ("expand(\(String(repeating: "9", count: 1233))*x^2+1)", "expand(\(String(repeating: "9", count: 1234))*x^2+1)"),
        ("det(\(matrix(32)))", "det(\(matrix(33)))"),
        ("det([2^511,0;0,1])", "det([2^512,0;0,1])"),
        ("total(\(dataset(4096)))", "total(\(dataset(4097)))"),
        ("sum(x,1,10000,x)", "sum(x,1,10001,x)"),
        ("product(1,1,10000,x)", "product(1,1,10001,x)"),
        ("sum(x,1,abs(-10000),x)", "sum(x,1,abs(-10001),x)"),
        ("det(identity(abs(-32)))", "det(identity(abs(-33)))"),
        ("det([factorial(98),0;0,1])", "det([factorial(100),0;0,1])"),
        ("eig([2,1;1,2])", "eig([factorial(100),1;1,1])"),
        ("expand(2^4095*x^2+1)", "expand(2^4096*x^2+1)"),
        ("isprime(2^1023+1)", "isprime(2^1024+1)"),
        ("factor(3^646)", "factor(2^1024+1)"),
        ("total(1:4096)", "total(1:4097)"),
        ("total(genvector(x,1,4096,1,x,1))", "total(genvector(x,1,4097,1,x,1))"),
    ]
    for (accepted, refused) in probes {
        let answer = await engine.evaluate(accepted)
        #expect(!answer.text.isEmpty && !answer.stopped && !answer.isError, Comment(rawValue: String(accepted.prefix(80))))
        let before = qalc_flint_started()
        #expect(await engine.evaluate(refused).nativeStatus == QALC_STATUS_SIZE_LIMIT, Comment(rawValue: String(refused.prefix(80))))
        #expect(qalc_flint_started() == before)
    }
    let oversizedForm = await Resolver().evaluate(EvaluationInput("factor(2^1024+1)"))
    #expect(oversizedForm.status.info?.code == "size-limit")
    #expect(oversizedForm.selected == .exact && oversizedForm.view != nil)
}

@Test func abandonedOptionalJobsDoNotStarveBaseEvaluation() async throws {
    let hold = FlintHold(2)
    let jobs = hold.seedBothSlots()
    defer { for job in jobs { job.cancel() }; hold.release() }
    try #require(await hold.reached())
    for job in jobs { job.cancel() }
    for job in jobs { #expect(await job.value.stopped) }
    #expect(await Engine().evaluate("2+3").text == "5")
    #expect(await Engine().evaluate("1/3+1/4").text == "7 ∕ 12")
    #expect(await Engine().evaluate("expand((x+1)^4)", preview: true).isBusy)
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(!(await Engine().evaluate("expand((x+1)^4)")).isBusy)
}

@Test @MainActor func stopTimeoutAndSaturationHaveDistinctStatuses() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    await model.waitForProgress()
    #expect(model.status == .workingForm("Partial fractions") && model.statusAction == "Stop ⌘.")
    hold.expire()
    await model.waitForEvaluation()
    #expect(model.status == .stopped("Stopped after 30 s") && model.statusAction == "Keep going")
    hold.release()
    try #require(await hold.reached(finished: true))
    let stopped = FlintHold(1)
    defer { stopped.release() }
    try await requestHeldAlternate(model, hold: stopped)
    #expect(model.stop())
    #expect(model.status == .stopped("Stopped") && model.statusAction == nil)
    stopped.release()
    try #require(await stopped.reached(finished: true))
}

@Test @MainActor func editAwayAndBackInvalidatesOldGeneration() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    model.input = "2+3"
    await model.waitForEvaluation()
    model.input = trigger
    await model.waitForEvaluation()
    let current = model.copyText
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(model.copyText == current && model.status == nil && model.pendingForm == nil)
}

@Test @MainActor func infoStatusHasNoGlyphAndKeepsFix() async throws {
    let model = barWithTestEditor()
    model.input = "e^ipi"
    await model.waitForEvaluation()
    #expect(model.status?.kind == "info")
    #expect(model.diagnostic?.fix?.replacement == "e^(iπ)")
    #expect(model.statusAction != nil && model.applyFix())
    #expect(model.input == "e^(iπ)")
    await model.waitForEvaluation()
    #expect(model.status == .info(AttributedString("Read as e^(iπ)")))
    #expect(model.diagnostic?.fix?.replacement == "e^ipi")
}

@Test @MainActor func admittedPendingViewKeepsOldSelectionAndCopy() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    #expect(model.pendingForm == .partialFractions && model.shown.form == .combined)
    #expect(model.copyText == combinedCopy)
    hold.release()
    await model.waitForEvaluation()
    #expect(model.pendingForm == nil && model.shown.form == .partialFractions)
    #expect(model.copyText != combinedCopy && model.status == nil)
}

@Test @MainActor func bothSlotsBusyRefusesOptionalWorkWithoutStopAction() async throws {
    let model = BarModel()
    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(2)
    let jobs = hold.seedBothSlots()
    defer { hold.release() }
    try #require(await hold.reached())
    let before = qalc_flint_started()
    model.select(.partialFractions)
    await model.waitForEvaluation()
    #expect(model.status?.text == AttributedString("Busy with an earlier calculation"))
    #expect(model.statusAction == nil && !model.stop())
    #expect(model.shownForm == .combined && model.pendingForm == nil && model.copyText == combinedCopy)
    #expect(qalc_flint_started() == before)
    hold.release()
    for job in jobs { _ = await job.value }
}

@Test @MainActor func simpleEditPublishesWhileBothFlintSlotsHeld() async throws {
    let hold = FlintHold(2)
    let jobs = hold.seedBothSlots()
    defer { hold.release() }
    try #require(await hold.reached())
    let model = BarModel()
    model.input = "2+3"
    await model.waitForEvaluation()
    #expect(model.answer == "5" && model.status == nil)
    model.input = "1/3+1/4"
    await model.waitForEvaluation()
    #expect(model.answer == "7 ∕ 12" && model.status == nil)
    hold.release()
    for job in jobs { _ = await job.value }
}

@Test @MainActor func stoppedWorkCannotExposeAnEarlierFix() async throws {
    let model = barWithTestEditor()
    model.input = "e^ipi"
    await model.waitForEvaluation()
    try #require(model.diagnostic?.fix != nil)

    model.input = trigger
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    model.select(.partialFractions)
    await model.waitForProgress()
    #expect(model.statusAction == "Stop ⌘." && model.diagnostic?.fix == nil && !model.applyFix())

    model.input = "1/(x^2-1)"
    await model.waitForEvaluation()
    #expect(model.shownForm == .combined && model.statusAction == nil)
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(model.shownForm == .combined)
}

@Test func boundedPolynomialKeepsCancellations() async {
    let engine = Engine()
    #expect(await engine.evaluate("expand(x^128*(x/x))").text == "x^128")
    #expect(await engine.evaluate("expand((x^128-x^128)*x+x^2)").text == "x²")
    let before = qalc_flint_started()
    #expect(await engine.evaluate("expand((x+1)^(100+29))").nativeStatus == QALC_STATUS_SIZE_LIMIT)
    #expect(qalc_flint_started() == before)
}

@Test @MainActor func legacyRecentRowsReopenWithRecomputedConditions() async throws {
    let legacy = Data(#"""
    {"id":"b4934f75-e9a0-4c1c-8af3-2b1a139fad6a","input":"(x^2-1)/(x-1)","text":"x + 1","approximate":false}
    """#.utf8)
    let row = try JSONDecoder().decode(RecentEntry.self, from: legacy)
    #expect(row.retained == nil)
    let model = barWithTestEditor()
    model.reuse(row)
    await model.waitForEvaluation()
    #expect(model.slot == "x ≠ 1" && model.copyText == "x + 1  (x ≠ 1)")
}

@Test @MainActor func guardedClipboardRoundTripKeepsValueAndConditions() async throws {
    let model = BarModel()
    let local = E2E.Clipboard()
    model.e2eClipboard = local
    model.input = "(x^2-1)/(x-1)"
    await model.waitForEvaluation()
    #expect(model.copyAnswer())
    let copied = ResultClipboard(text: try #require(local.text), data: local.data)
    let payload = try #require(copied.payload)
    #expect(payload.conditions.map(\.text) == ["x ≠ 1"])
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    // The pasteboard service is unavailable inside some workspace sandboxes.
    if copied.write(to: pasteboard) {
        #expect(pasteboard.pasteboardItems?.count == 1)
        #expect(pasteboard.pasteboardItems?.first?.types.contains(ResultClipboard.type) == true)
        #expect(ResultClipboard(reading: pasteboard)?.payload == payload)
    } else {
        #expect(ProcessInfo.processInfo.environment["SANGI_REQUIRE_SYSTEM_PASTEBOARD"] != "1",
                "The system pasteboard must accept a private result item")
    }
    model.input = try #require(model.prepareResultPaste(copied))
    await model.waitForEvaluation()
    #expect(model.answer == "x + 1" && model.slot == "x ≠ 1" && model.status == nil)
}

@Test @MainActor func roundedClipboardViewRetainsExactValueAndSelectedForm() async throws {
    let model = BarModel()
    let clipboard = E2E.Clipboard()
    model.e2eClipboard = clipboard
    model.input = "sqrt(2) to decimal"
    await model.waitForEvaluation()
    #expect(model.shownForm == .decimal)
    #expect(model.copyAnswer())
    let copied = ResultClipboard(text: try #require(clipboard.text), data: clipboard.data)
    let payload = try #require(copied.payload)
    #expect(payload.fidelity == .exact && payload.form == .decimal)
    model.input = try #require(model.prepareResultPaste(copied))
    await model.waitForEvaluation()
    #expect(model.shownForm == .decimal)
    model.select(.exact)
    await model.waitForEvaluation()
    #expect(model.answer == "√(2)" && !model.approximate)
}

@Test @MainActor func guardedPublicPasteDoesNotMultiplyAnnotation() async {
    let model = barWithTestEditor()
    model.input = "1  (x ≠ 0)"
    await model.waitForEvaluation()
    #expect(model.answer == "1" && model.slot == "x ≠ 0")
    #expect(model.status == .info("Pasted with condition x ≠ 0"))
    #expect(model.statusAction == "Paste expression only")
    #expect(model.applyFix() && model.input == "1")
    await model.waitForEvaluation()
    #expect(model.slot == nil && model.status == nil)
}

@Test @MainActor func clipboardPayloadRequiresVersionBoundsAndMatchingText() async throws {
    let base = ResultClipboard.Payload(v: 1, value: "value n q -1 0 1 1 ", conditions: [], fidelity: .exact,
                                       interpretation: .init(expression: "1", degrees: false, caretIsXOR: false),
                                       form: .exact)
    let item = ResultClipboard(text: "1", payload: base)
    #expect(item.payload == base)
    #expect(ResultClipboard(text: "2", data: item.data).payload == nil)
    let data = try #require(item.data)
    var changed = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    changed["fidelity"] = "rounded"
    #expect(ResultClipboard(text: "1", data: try JSONSerialization.data(withJSONObject: changed)).payload == nil)
    let wrongVersion = ResultClipboard.Payload(v: 2, value: base.value, conditions: [], fidelity: .exact,
                                               interpretation: base.interpretation, form: .exact)
    #expect(ResultClipboard(text: "1", payload: wrongVersion).payload == nil)
    #expect(ResultClipboard(text: "1", data: Data(repeating: 32, count: ResultClipboard.maxBytes + 1)).payload == nil)
    let nestedJSON = Data((String(repeating: "[", count: 33) + String(repeating: "]", count: 33)).utf8)
    #expect(ResultClipboard(text: "1", data: nestedJSON).payload == nil)
    let deep = ResultClipboard.Payload(v: 1, value: "value " + String(repeating: "- 1 ", count: 33) + "n q -1 0 1 1 ",
                                       conditions: [], fidelity: .exact, interpretation: base.interpretation, form: .exact)
    #expect(await Engine().restore(deep) == nil)
    let malformedNativeItem = ResultClipboard(text: "1  (x ≠ 0)", payload: deep)
    let model = BarModel()
    model.input = try #require(model.prepareResultPaste(malformedNativeItem))
    await model.waitForEvaluation()
    #expect(model.answer == "1" && model.slot == "x ≠ 0")
    #expect(model.statusAction == "Paste expression only")
}

@Test func ordinaryParenthesisedPasteIsNotAnAnnotation() async {
    #expect(Reading.conditionAnnotation(in: "x + 1  (2)") == nil)
    let answer = await Engine().evaluate("x + 1  (2)")
    #expect(answer.text == "x + 2" && answer.message == nil)
}

@Test @MainActor func selectedInputWinsOverAnswerCopy() async {
    let model = BarModel()
    let clipboard = E2E.Clipboard()
    model.e2eClipboard = clipboard
    model.input = "6*7"
    await model.waitForEvaluation()
    _ = clipboard.write("selected")
    #expect(!model.copyFromKeyboard(hasSelection: true, beep: { Issue.record("Unexpected beep") }))
    #expect(clipboard.text == "selected" && clipboard.data == nil)
}

@Test @MainActor func unfinishedCopyDoesNotWriteHeldAnswer() async {
    let model = BarModel()
    let clipboard = E2E.Clipboard()
    model.e2eClipboard = clipboard
    model.input = "6*7"
    await model.waitForEvaluation()
    _ = clipboard.write("before")
    model.input = "6*7 mod"
    var beeps = 0
    #expect(model.copyFromKeyboard(hasSelection: false, beep: { beeps += 1 }))
    #expect(beeps == 1 && clipboard.text == "before")
    await model.waitForEvaluation()
    #expect(model.answerStale && !model.canCopy && model.answer == "42")
}

@Test @MainActor func pendingFormCopyUsesCurrentRendition() async throws {
    let model = BarModel()
    let clipboard = E2E.Clipboard()
    model.e2eClipboard = clipboard
    model.input = "(x^2-1)/(x-1)/(x-2)"
    await model.waitForEvaluation()
    let hold = FlintHold(1)
    defer { hold.release() }
    try await requestHeldAlternate(model, hold: hold)
    #expect(model.copyAnswer())
    #expect(clipboard.text == "(x + 1)/(x - 2)  (x ≠ 1)")
    hold.release()
    await model.waitForEvaluation()
    #expect(model.shownForm == .partialFractions && model.slot == "x ≠ 1")
}

@Test func guardedLatexAndEstimatePublicText() async {
    let resolver = Resolver()
    let pasted = await resolver.evaluate(EvaluationInput(#"\frac{1}{2} \quad (x \neq 1)"#))
    #expect(pasted.view?.text == "1 ∕ 2")
    #expect(pasted.view?.copyText == "1/2  (x ≠ 1)")
    let closed = await resolver.evaluate(EvaluationInput("1  (sin(0) ≠ 0)"))
    #expect(closed.status.validity == .undefined)
    let estimate = await resolver.evaluate(EvaluationInput("integral(sin(x^3),0,1)"))
    #expect(estimate.view?.copyText?.hasPrefix("≈ ") == true)
    let replay = await resolver.evaluate(EvaluationInput(estimate.view?.copyText ?? ""))
    #expect(replay.metadata.retainedFidelity == .rounded)
    #expect(replay.view?.displayFidelity == .rounded)
    let searched = await resolver.evaluate(EvaluationInput("solve cos(x)=x"))
    #expect(searched.view?.copyText?.hasSuffix("  (searched −20…20)") == true)
}

@Test @MainActor func privateSamplePasteDoesNotDrawAgain() async throws {
    let model = BarModel()
    let board = E2E.Clipboard()
    model.e2eClipboard = board
    model.input = "rand()"
    await model.waitForEvaluation()
    let original = model.answer
    #expect(!original.isEmpty && model.copyAnswer())
    let copied = ResultClipboard(text: try #require(board.text), data: board.data)
    #expect(copied.payload != nil)
    model.input = try #require(model.prepareResultPaste(copied))
    await model.waitForEvaluation()
    #expect(model.answer == original)
}
