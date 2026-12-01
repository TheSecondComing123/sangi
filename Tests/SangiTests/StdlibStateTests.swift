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
            #expect(!Resolver.offers(for: answer, code: code).isEmpty)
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
    #expect(model.status == nil)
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
