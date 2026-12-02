import CQalc
import Testing
@testable import Sangi

@Test func rationalInequalityExcludesCancelledPolesAndRespectsEndpoints() async {
    let resolver = Resolver()
    for (source, copy) in [
        ("solve((x-1)/(x+2)<=0,x)", "(-2, 1]"),
        ("solve((x^2-1)/(x-1)>=2,x)", "(1, inf)"),
        ("solve((x^2-1)/(x-1)<=2,x)", "(-inf, 1)"),
        ("solve((x^2-1)/(x-1)^2<=0,x)", "[-1, 1)"),
        ("solve((x-1)^2/(x+2)^2<=0,x)", "{1}"),
        ("solve((x-1)^2/(x+2)^2>0,x)", "(-inf, -2) union (-2, 1) union (1, inf)"),
        ("solve(0/(x^2-1)>=0,x)", "(-inf, -1) union (-1, 1) union (1, inf)"),
        ("solve(1/x <= 1/x,x)", "(-inf, 0) union (0, inf)"),
        ("solve(1/(x+1)^10<2/(x+1)^10,x)", "(-inf, -1) union (-1, inf)"),
        ("solve(1/(-x)>0,x)", "(-inf, 0)"),
        ("solve(((-x)^3 ≥ -8),x)", "(-inf, 2]"),
        ("solve t>3", "(3, inf)"),
        ("solve(t>3,t) over R", "(3, inf)"),
        ("x^2 >= 4 for x", "(-inf, -2] union [2, inf)"),
        ("solve(2*x>=1/3,x)", "[1/6, inf)"),
        ("solve((x^3-2)/(x^3-2)>=1,x)", "(-inf, RootOf(x^3 - 2, 1)) union (RootOf(x^3 - 2, 1), inf)"),
        ("solve((x^2-2)/(x^2-2)>=1,x)", "(-inf, -sqrt(2)) union (-sqrt(2), sqrt(2)) union (sqrt(2), inf)")
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == copy, Comment(rawValue: source))
        #expect(result.metadata.coverage == .complete && result.status.info == nil, Comment(rawValue: source))
        #expect(result.view?.visibleConditions == [])
    }
}

@Test func shortenedRationalStillReportsAuthoredDomain() async throws {
    let engine = Engine()
    let authored = "(x^2-1)/(x-1)"
    let shortened = await engine.evaluate(authored, captureValue: true, canonical: true)
    #expect(shortened.text == "x + 1")
    let retained = try #require(shortened.value)
    let throughBinding = await engine.evaluate("domain(P,x)", bindings: ["P": retained], canonical: true)
    #expect(throughBinding.text == "ℝ ∖ {1}")
    #expect(throughBinding.conditions.map(\.text) == ["x ≠ 1"])
    #expect(throughBinding.visibleConditions.isEmpty)
    let throughSolve = await engine.evaluate("solve(P>=2,x)", bindings: ["P": retained], canonical: true)
    #expect(throughSolve.text == "(1, ∞)")
    let throughAnnotation = await engine.evaluate("domain(x+1,x)  (x ≠ 1)", canonical: true)
    #expect(throughAnnotation.text == "ℝ ∖ {1}")
    let shadowed = await engine.evaluate("domain(1/x,x)", bindings: ["x": retained], canonical: true)
    #expect(shadowed.text == "ℝ ∖ {0}")

    let resolver = Resolver(engine: engine)
    let domain = await resolver.evaluate(EvaluationInput("domain(1/(x^2-1),x)"))
    let predicate = await resolver.view(FormRequest(.inequality), of: domain)
    #expect(predicate.view?.copyText == "x in R, x != -1 and x != 1")
    for (input, expected, coverage) in [
        ("domain(((x^2-1)/(x-1))/(x+1),x)", "ℝ ∖ {−1, 1}", Coverage.complete),
        ("domain(1/(x^2+1),x)", "ℝ", .provedAll),
        ("domain((1/t)^0,t)", "ℝ ∖ {0}", .complete),
        ("domain(1/((x^2-1)/(x-1)),x)", "ℝ ∖ {−1, 1}", .complete),
        ("domain(1/x+1/(2x)+1/(-x),x)", "ℝ ∖ {0}", .complete)
    ] {
        let result = await resolver.evaluate(EvaluationInput(input))
        #expect(result.view?.text == expected && result.metadata.coverage == coverage, Comment(rawValue: input))
    }
}

@Test @MainActor func intervalCopyPreservesOpenAndClosedBounds() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let interval = await resolver.evaluate(EvaluationInput("solve((x-1)/(x+2)<=0,x)"))
    let value = try #require(interval.value)
    #expect(interval.rowForms == [.intervals, .inequality, .latex])
    #expect(interval.copyText(style: .plain) == "(-2, 1]")
    #expect(interval.copyText(style: .unicode) == "(−2, 1]")
    #expect(interval.view?.tree?.spoken == "x is between minus 2, exclusive, and 1, inclusive")
    let inequality = await resolver.view(FormRequest(.inequality), of: interval)
    #expect(inequality.value === value && inequality.view?.copyText == "-2 < x <= 1")
    #expect(inequality.copyText(style: .unicode) == "−2 < x ≤ 1")
    let latex = await resolver.view(FormRequest(.latex), of: inequality)
    #expect(latex.value === value && latex.view?.copyText == #"\left(-2, 1\right]"#)

    let snapshot = try #require(value.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: interval.metadata.conditions,
                                          fidelity: .exact,
                                          interpretation: .init(expression: "solve((x-1)/(x+2)<=0,x)", degrees: false, caretIsXOR: false),
                                          form: .inequality)
    let restored = try #require(await engine.replay(payload, form: .inequality))
    #expect(restored.tree == inequality.view?.tree)
    #expect(restored.conditions == interval.metadata.conditions)
    let bound = await engine.evaluate("ans", bindings: ["ans": value], canonical: true)
    #expect(bound.tree == interval.view?.tree && bound.conditions == interval.metadata.conditions)
}

@Test func rationalSetsDistinguishUnsupportedEmptyAndAll() async {
    let resolver = Resolver()
    for input in ["solve(sin(x)>0,x)", "solve(1<x<3,x)", "solve(x+y>0,x)",
                  "solve(x>0,x) over C", "domain(sqrt(x),x)", "solve(x>1 m,x)",
                  "solve(x>π,x)", "domain(x^(1/2),x)", "domain(1/(1 K+1),K)",
                  "solve(K<2 K,K)", "solve(x>0,x) over Q", "solve(x>0,x) over Z", "domain(1/x,x) over Z"] {
        let result = await resolver.evaluate(EvaluationInput(input))
        #expect(result.status.validity == .unsupported && result.metadata.coverage == nil && result.view == nil,
                Comment(rawValue: input))
    }
    let empty = await resolver.evaluate(EvaluationInput("solve(x^2+1<0,x)"))
    #expect(empty.metadata.coverage == .provedEmpty && empty.view == nil)
    #expect(empty.status.info?.message == "No real solutions" && empty.status.info?.action == nil)
    let all = await resolver.evaluate(EvaluationInput("solve(x^2+1>0,x)"))
    #expect(all.metadata.coverage == .provedAll && all.view?.text == "ℝ")
    let nowhere = await resolver.evaluate(EvaluationInput("domain(1/(x-x),x)"))
    #expect(nowhere.metadata.coverage == .provedEmpty && nowhere.status.info?.message == "Empty real domain")
    let undefined = await resolver.evaluate(EvaluationInput("solve(1/0>0,x)"))
    #expect(undefined.status.validity == .undefined && undefined.metadata.coverage == nil)
    let overDegree = await resolver.evaluate(EvaluationInput("solve(x^17>0,x)"))
    #expect(overDegree.status.info?.code == "size-limit")
    let overProductDegree = await resolver.evaluate(EvaluationInput("solve(x^16*x>0,x)"))
    #expect(overProductDegree.status.info?.code == "size-limit")
    let atCap = (1...32).map { "(1/(x-\($0)))^0" }.joined(separator: "+")
    let exclusions = (1...32).map(String.init).joined(separator: ", ")
    let accepted = await resolver.evaluate(EvaluationInput("domain(\(atCap),x)"))
    #expect(accepted.view?.copyText == "R \\ {\(exclusions)}")
    let overGuards = await resolver.evaluate(EvaluationInput("domain(\(atCap)+(1/(x-33))^0,x)"))
    #expect(overGuards.status.info?.code == "size-limit")
}

@Test func realSetCertifiesEndpointOrderingBeforePublishing() async {
    let resolver = Resolver()
    let closeRationals = await resolver.evaluate(EvaluationInput("solve((x-1)*(x-1-1/2^1100)>0,x)"))
    #expect(closeRationals.metadata.coverage == .complete && closeRationals.view?.copyText?.hasPrefix("(-inf, 1) union (") == true)
    let unresolved = await resolver.evaluate(EvaluationInput("solve((x^2-2)*(x^2-2+1/2^1100)>0,x)"))
    #expect(unresolved.status.validity == .unsupported && unresolved.metadata.coverage == nil && unresolved.view == nil)
}

@Test func realSetClipboardAcceptsWiderDerivedFactor() async throws {
    let engine = Engine()
    let coefficient = try #require((await engine.evaluate("2^4096-1")).tree?.exactCopy(.plain))
    let source = "domain(1/(x^3+\(coefficient)*x^2-\(coefficient)*x-1),x)"
    let answer = await Resolver(engine: engine).evaluate(EvaluationInput(source))
    let value = try #require(answer.value)
    let snapshot = try #require(value.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: answer.metadata.conditions,
                                          fidelity: .exact,
                                          interpretation: .init(expression: source, degrees: false, caretIsXOR: false),
                                          form: .intervals)
    let restored = try #require(await engine.replay(payload, form: .intervals))
    #expect(answer.view?.tree == restored.tree && restored.isRealSet)
}

@Test func rationalSetWorkerHonorsStopAndResumesCheckpoint() async throws {
    let engine = Engine()
    let input = "solve(x^16-17*x+1<=0,x)"
    _ = await engine.evaluate("2+3")
    for timeout in [false, true] {
        let hold = FlintHold(1)
        let task = Task { await engine.evaluate(input, captureValue: true, canonical: true, hold: hold) }
        defer { task.cancel(); hold.release() }
        try #require(await hold.reached())
        #expect(await engine.evaluate("1/3+1/4").text == "7 ∕ 12")
        if timeout { hold.expire() } else { task.cancel() }
        let stopped = await task.value
        #expect(stopped.stopped && stopped.text.isEmpty && stopped.value == nil)
        hold.release()
        try #require(await hold.reached(finished: true))
        if timeout {
            #expect(stopped.nativeStatus == QALC_STATUS_TIMEOUT)
            let checkpoint = try #require(stopped.checkpoint)
            let resumed = await engine.evaluate(input, captureValue: true, canonical: true, resuming: checkpoint)
            #expect(resumed.isRealSet && resumed.native?.coverage == .complete)
        }
    }
}
