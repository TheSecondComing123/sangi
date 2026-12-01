import Foundation
import Synchronization
import Testing
@testable import Sangi

private let cosineBracket = "nsolve(cos(x)=x, x, 0, 1)"

@Test func continuousBracketCertifiesExistenceOnly() async {
    let resolver = Resolver()
    let result = await resolver.evaluate(EvaluationInput(cosineBracket))
    #expect(result.view?.text == "x ≈ 0.7390851332")
    #expect(result.metadata.coverage == .bracketed("0", "1"))
    #expect(result.metadata.retainedFidelity == .estimate)
    #expect(result.rowForms == [.decimal, .scientific, .latex])
    #expect(result.slot == "on [0, 1]" && result.status.info == nil)

    for source in ["nsolve(x^3-x,x,-2,2)", "nsolve(sqrt(x-1)=1/2,x,1,4)",
                   "nsolve(x^(1/2)=1/2,x,0,4)", "nsolve(log(x)=1,x,1,11)",
                   "nsolve(1/(t^2+1)=1/2,t,0,2)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.coverage?.kind == .bracketed && result.view != nil, Comment(rawValue: source))
    }
}

@Test func singularBracketDoesNotCertifyRoot() async {
    let resolver = Resolver()
    for source in ["nsolve(1/x=0,x,-1,1)", "nsolve(x/x=1,x,-1,1)",
                   "nsolve(tan(x)=0,x,1,2)", "nsolve(ln(x)=0,x,-1,2)",
                   "nsolve(((x^2-2)^3)/(x^2-2)^2=0,x,1,2)", "nsolve(floor(x)=1/2,x,0,1)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view == nil && result.value == nil, Comment(rawValue: source))
        #expect(result.metadata.coverage?.kind == .searched)
        #expect(result.status.info?.code == "uncertified-bracket")
    }
    let candidate = await resolver.evaluate(EvaluationInput("nsolve((x^2-2)/(x-1/3)^2=0,x,0,2)"))
    #expect(candidate.metadata.coverage == .searched("0", "2"))
    #expect(candidate.view?.copyText == "x ≈ 1.414213562  (candidate on [0, 2])")
    #expect(candidate.retainedRootErrorBound == nil)
    let sampledZero = await resolver.evaluate(EvaluationInput("nsolve((x-2)/(x-3)^2=0,x,0,4)"))
    #expect(sampledZero.view?.text == "x ≈ 2")
    #expect(sampledZero.metadata.coverage == .searched("0", "4"))
}

@Test func bracketEndpointAndSearchMissAreDistinct() async {
    let resolver = Resolver()
    for (source, answer) in [
        ("nsolve(x=0,x,0,1)", "x = 0"),
        ("nsolve((x=0),x,-1,0)", "x = 0"),
        ("nsolve(x=1/3,x,1/3,1)", "x = 1 ∕ 3"),
        ("nsolve(sin(x)=0,x,pi,4)", "x = π"),
        ("nsolve(ln(x)=1,x,e,4)", "x = e"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == answer, Comment(rawValue: source))
        #expect(result.metadata.coverage?.kind == .bracketed)
        #expect(result.metadata.retainedFidelity == .exact && result.retainedRootErrorBound == "0")
    }
    let explicitDecimal = await resolver.evaluate(EvaluationInput("nsolve(x=1/8,x,1/8,1) as decimal"))
    #expect(explicitDecimal.view?.text == "x = 0.125")
    let zero = await resolver.evaluate(EvaluationInput("nsolve(x=0,x,0,1)"))
    #expect(zero.rowForms == [.exact, .latex])
    let negative = await resolver.evaluate(EvaluationInput("nsolve(x=-9,x,-10,-9)"))
    #expect(negative.rowForms == [.exact, .latex])
    let zeroScientific = await resolver.view(FormRequest(.scientific), of: zero)
    #expect(zeroScientific.selected == .scientific && zeroScientific.view?.text == zero.view?.text)
    let fortyTwo = await resolver.evaluate(EvaluationInput("nsolve(x=42,x,40,42)"))
    #expect(fortyTwo.rowForms == [.exact, .scientific, .latex])
    #expect(await resolver.view(FormRequest(.scientific), of: fortyTwo).view?.text == "x = 4.2E1")
    let miss = await resolver.evaluate(EvaluationInput("nsolve(x^2+1=0,x,0,2)"))
    #expect(miss.metadata.coverage == .searched("0", "2"))
    #expect(miss.status.info?.message == "No root found in [0, 2]")
    #expect(miss.view == nil && miss.status.info?.action == nil)
    for source in ["nsolve(x,x,1,0)", "nsolve(x,x,1,1)", "nsolve(x,x,0,inf)",
                   "nsolve(x,x,0,1+i)", "nsolve(x,x,0,x)", "nsolve(x,x,0,1) over C"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.metadata.coverage == nil, Comment(rawValue: source))
    }
}

@Test func numericRootReportsActualScopeAndError() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let engine = Engine(observeNative: { operation in calls.withLock { $0.append(operation) } })
    let resolver = Resolver(engine: engine)
    let result = await resolver.evaluate(EvaluationInput("nsolve(cos(x)=x,x,1/10,9/10)"))
    let retained = try #require(result.value)
    #expect(result.metadata.coverage == .bracketed("1 ∕ 10", "9 ∕ 10"))
    let bound = try #require(result.retainedRootErrorBound.flatMap(Double.init))
    #expect(bound > 0 && bound < 1e-11)
    let shown = try #require(result.view?.text.split(separator: " ").last.flatMap { Double($0) })
    #expect(abs(cos(shown) - shown) < 1e-9)
    #expect(shown > 0.1 && shown < 0.9)
    let scientific = await resolver.view(FormRequest(.scientific), of: result)
    #expect(scientific.value === retained && scientific.selected == .scientific)
    #expect(scientific.view?.text == "x ≈ 7.390851332E−1")
    let latex = await resolver.view(FormRequest(.latex), of: scientific)
    #expect(latex.value === retained && latex.retainedRootErrorBound == result.retainedRootErrorBound)
    #expect(latex.view?.copyText == #"x \approx 0.7390851332 \quad \text{on }[\frac{1}{10}, \frac{9}{10}]"#)
    #expect(calls.withLock { $0 } == [.evaluate, .format])

    let snapshot = try #require(retained.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .estimate,
        interpretation: .init(expression: "x ≈ 0.7390851332", degrees: false, caretIsXOR: false), form: .scientific)
    let restored = try #require(await engine.replay(payload, form: .scientific))
    #expect(restored.text == scientific.view?.text && restored.note == result.slot)
    #expect(restored.native?.retainedRootErrorBound == result.retainedRootErrorBound)
    #expect(calls.withLock { $0 } == [.evaluate, .format, .format])
}

@Test func bracketedSolveScopesTargetAndKeepsAuthoredAngles() async throws {
    let engine = Engine()
    let saved = try #require(await engine.evaluate("45", captureValue: true).value)
    var degrees = MathOptions()
    degrees.degrees = true
    let bare = await engine.evaluate("solve sin(t)=1/2 on [15,t] for t", bindings: ["t": saved], math: degrees)
    #expect(bare.text == "t ≈ 30.00000000" && bare.note == "on [15, 45]")
    let explicit = await engine.evaluate("nsolve(cos(x*rad)=x,x,0,1)", math: degrees)
    #expect(explicit.text == "x ≈ 0.7390851332")
    let phrase = await engine.evaluate("solve cos(x)=x for x on [0, 1]")
    #expect(phrase.text == explicit.text)
    #expect(await engine.evaluate("solve cos(x)=x on").unfinished)
    #expect(await engine.evaluate("solve x = on").text == "x = on")
}

@Test @MainActor func numericalSolveBarFormatsRetainedRoot() async {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let bar = BarModel(engine: Engine(observeNative: { operation in calls.withLock { $0.append(operation) } }))
    bar.input = cosineBracket
    await bar.waitForEvaluation()
    #expect(bar.shownForm == .decimal)
    #expect(calls.withLock { $0.filter { $0 == .evaluate }.count } == 1)
    bar.select(.scientific)
    await bar.waitForEvaluation()
    #expect(bar.shownForm == .scientific)
    #expect(calls.withLock { $0.filter { $0 == .evaluate }.count } == 1)
}

@Test func cancelledBracketRequestCannotPublishARoot() async {
    let (entered, marker) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let release = DispatchSemaphore(value: 0)
    let engine = Engine(observeNative: { operation in
        if operation == .evaluate {
            marker.yield()
            release.wait()
        }
    })
    let solve = Task { await engine.evaluate(cosineBracket, captureValue: true) }
    for await _ in entered { break }
    solve.cancel()
    release.signal()
    marker.finish()
    let result = await solve.value
    #expect(result.stopped && result.text.isEmpty && result.value == nil)
    #expect(await Engine().evaluate("2+3").text == "5")
}
