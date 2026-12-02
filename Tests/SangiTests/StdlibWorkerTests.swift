#if DEBUG
import CQalc
import Darwin
import Foundation
import Testing
@testable import Sangi

private let semiprime = "1000000016000000063"
private let factorSource = "factor(\(semiprime))"
private let stagedSource = "factor(3*(2^127-1))"
private var workerExecutable: String {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: ".build/debug/Sangi").path
}

private func factorTask(_ source: String = factorSource, engine: Engine,
                        resuming: EngineValue? = nil) -> Task<Answer, Never> {
    Task { await engine.evaluate(source, form: .factors, captureValue: true, resuming: resuming) }
}

private func waitForWorker(_ probe: FactorWorkerProbe, _ context: Comment = "") async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !probe.entered && !probe.reaped && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(probe.entered, context)
    try #require(probe.pid > 0)
}

@Test func cancelledHelperIsReapedAndCannotPublish() async throws {
    let probe = FactorWorkerProbe(executable: workerExecutable)
    let engine = Engine(factorWorkerProbe: probe)
    let task = factorTask(engine: engine)
    defer { task.cancel() }
    try await waitForWorker(probe)
    #expect(!probe.reaped)
    task.cancel()
    let cancelled = await task.value
    #expect(cancelled.stopped && cancelled.text.isEmpty && cancelled.value == nil && cancelled.checkpoint == nil)
    #expect(probe.reaped)
    #expect(await engine.evaluate("2+3").text == "5")
}

@Test func workerProtocolRejectsWrongRequestOrOverlongReply() async {
    for fault in [QALC_FACTOR_WRONG_ID, QALC_FACTOR_OVERLONG] {
        let probe = FactorWorkerProbe(executable: workerExecutable, fault: fault)
        let answer = await factorTask(engine: Engine(factorWorkerProbe: probe)).value
        #expect(probe.pid > 0 && probe.reaped)
        #expect(answer.isError && answer.nativeStatus == QALC_STATUS_ERROR)
        #expect(answer.text.isEmpty && answer.value == nil && answer.checkpoint == nil)
    }
}

@Test func workerCrashKeepsBaseLaneAndRejectsTruncatedResult() async throws {
    let probe = FactorWorkerProbe(executable: workerExecutable, fault: QALC_FACTOR_TRUNCATE)
    let engine = Engine(factorWorkerProbe: probe)
    let task = factorTask(engine: engine)
    defer { task.cancel() }
    try await waitForWorker(probe)

    let previewProbe = FactorWorkerProbe(executable: workerExecutable, fault: 0)
    let preview = await Engine(factorWorkerProbe: previewProbe).evaluate(factorSource, form: .factors, preview: true)
    #expect(preview.isBusy && previewProbe.pid == 0)
    #expect(await engine.evaluate("2+3").text == "5")
    try #require(!probe.reaped)
    try #require(kill(probe.pid, SIGKILL) == 0)
    let failed = await task.value
    #expect(probe.reaped)
    #expect(failed.isError && failed.text.isEmpty && failed.value == nil && failed.checkpoint == nil)

    let badReply = FactorWorkerProbe(executable: workerExecutable, fault: QALC_FACTOR_WRONG_ID, stage: 1)
    let rejected = await Resolver(engine: Engine(factorWorkerProbe: badReply))
        .evaluate(EvaluationInput(stagedSource))
    #expect(badReply.reaped)
    #expect(rejected.status.validity == .invalidInput && rejected.status.info?.message == "Couldn't finish factoring")
    #expect(rejected.checkpoint == nil && rejected.view?.form != .factored)

    let recoveryProbe = FactorWorkerProbe(executable: workerExecutable, fault: 0)
    let recovered = await factorTask(engine: Engine(factorWorkerProbe: recoveryProbe)).value
    #expect(recovered.text == "1000000007 ⋅ 1000000009")
    #expect(recoveryProbe.reaped)
}

@Test func workerTimeoutCheckpointCannotCrossRequest() async throws {
    func expire(_ input: String, stage: UInt32, resuming: EngineValue? = nil) async throws -> Answer {
        let probe = FactorWorkerProbe(executable: workerExecutable, stage: stage)
        let task = factorTask(input, engine: Engine(factorWorkerProbe: probe), resuming: resuming)
        defer { task.cancel() }
        try await waitForWorker(probe, Comment(rawValue: "\(input), stage \(stage), resume \(resuming != nil)"))
        probe.expire()
        let answer = await task.value
        #expect(answer.nativeStatus == QALC_STATUS_TIMEOUT && answer.stopped)
        #expect(probe.reaped)
        return answer
    }

    let partial = try await expire(stagedSource, stage: 1)
    #expect(partial.text == "3 ⋅ …" && partial.note == "39")
    try #require(partial.resumable)
    let checkpoint = try #require(partial.value)
    let resumed = try await expire(stagedSource, stage: 0, resuming: checkpoint)
    #expect(resumed.text == "3 ⋅ …" && resumed.resumable && resumed.value != nil)

    let sameValue = try await expire("factor(510423550381407695195061911147652317181)", stage: 0, resuming: checkpoint)
    #expect(sameValue.text.isEmpty && !sameValue.resumable && sameValue.value == nil)
    let probe = FactorWorkerProbe(executable: workerExecutable)
    let resolver = Resolver(engine: Engine(factorWorkerProbe: probe))
    let task = Task { await resolver.evaluate(EvaluationInput("factor(2*\(semiprime))")) }
    defer { task.cancel() }
    try await waitForWorker(probe)
    probe.expire()
    let early = await task.value
    #expect(early.view?.text == "2 ⋅ …" && early.metadata.coverage == .partial)
    #expect(early.status.info?.action == "Retry" && early.checkpoint == nil)
    #expect(probe.reaped)
}

@Test func factorFallsBackWhenHelperCannotLaunch() async {
    let probe = FactorWorkerProbe(executable: workerExecutable + ".missing", fault: 0)
    let answer = await factorTask(engine: Engine(factorWorkerProbe: probe)).value
    #expect(probe.pid == 0)
    #expect(answer.text == "1000000007 ⋅ 1000000009")
}
#endif
