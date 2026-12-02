import Dispatch
import Testing
@testable import Sangi

@Test func distributionPointMassesAndEdges() async {
    let resolver = Resolver()
    for (source, text) in [
        ("normpdf(inf)", "0"), ("normpdf(-inf,2,3)", "0"),
        ("binompmf(0,0,1/3)", "1"), ("binomcdf(0,0,1/3)", "1"),
        ("binompmf(0,10,0)", "1"), ("binompmf(1,10,0)", "0"), ("binomcdf(1,10,0)", "1"),
        ("binompmf(10,10,1)", "1"), ("binomcdf(9,10,1)", "0"), ("binomcdf(10,10,1)", "1"),
        ("poissonpmf(0,0)", "1"), ("poissonpmf(1,0)", "0"), ("poissoncdf(0,0)", "1"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.successful && result.view?.text == text, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact && result.view?.displayFidelity == .exact)
    }

    let pdf = await resolver.evaluate(EvaluationInput("normpdf(0,0,1/10)"))
    #expect(pdf.view?.text == "≈ 3.98942" && pdf.metadata.retainedFidelity == .exact)
    #expect(pdf.view?.copyText == "≈ 3.98942")
    let exact = await resolver.view(FormRequest(.exact), of: pdf)
    #expect(exact.view?.displayFidelity == .exact && exact.value === pdf.value)
    let symbolic = await resolver.evaluate(EvaluationInput("normpdf(0,0,pi) as exact"))
    #expect(symbolic.status.successful && symbolic.view?.displayFidelity == .exact)

    for source in ["normpdf(0,0,0)", "normpdf(0,0,-pi)", "normpdf(i)", "normpdf(0,inf)",
                   "normpdf(0,0,1 m)", "normpdf(0,0,interval(1,2))"] {
        let invalid = await resolver.evaluate(EvaluationInput(source))
        #expect(invalid.status.validity == .invalidInput && invalid.view == nil, Comment(rawValue: source))
    }
    let tooFar = await resolver.evaluate(EvaluationInput("normpdf(1e9)"))
    #expect(tooFar.status.info?.code == "size-limit" && tooFar.view == nil)
}

@Test func normalInverseHonorsBoundaryAndScale() async {
    let resolver = Resolver()
    for (source, text, copy) in [
        ("norminv(0,7,2)", "−∞", "-inf"), ("norminv(1,7,2)", "+∞", "inf"),
        ("norminv(.5,3,2)", "3", "3"), ("norminv(.5,pi,2) as exact", "π", "pi"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.successful && result.view?.text == text, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact && result.view?.copyText == copy)
    }
    for (source, text) in [
        ("norminv(0.975)", "≈ 1.95996"), ("invnorm(0.975,3,2)", "≈ 6.91993"),
        ("norminv(1e-100)", "≈ −21.2735"), ("norminv(1-1e-100)", "≈ 21.2735"),
        ("norminv(.5+1e-100)", "≈ 2.50663 × 10⁻¹⁰⁰"), ("norminv(.5-1e-100)", "≈ −2.50663 × 10⁻¹⁰⁰"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == text && result.selected == .decimal, Comment(rawValue: source))
        #expect(result.selectedBy == .measurement && result.view?.copyText?.hasPrefix("≈ ") == true)
        #expect(result.metadata.retainedFidelity == .rounded && !result.rowForms.contains(.exact))
    }
    for source in ["norminv(-1)", "norminv(1.5)", "norminv(inf)", "norminv(1,0,0)", "norminv(0,0,-1)",
                   "norminv(.5,0,inf)", "norminv(.5,0,1+i)", "norminv(.5,1 m)",
                   "norminv(1,0,-exp(1))==norminv(1,0,-exp(1))", "1+norminv(1.5)"] {
        let invalid = await resolver.evaluate(EvaluationInput(source))
        #expect(invalid.status.validity == .invalidInput && invalid.view == nil, Comment(rawValue: source))
    }
}

@Test func discreteProbabilityChecksCountsAndEndpoints() async {
    let resolver = Resolver()
    for (source, copy) in [
        ("binompmf(3,10,1/2)", "15/128"), ("binomcdf(3,10,1/2)", "11/64"),
        ("binomcdf(3.9,10,1/2)", "11/64"), ("binomcdf(4,5,1/3)", "242/243"),
        ("binompmf(-1,10,1/2)", "0"), ("binompmf(11,10,1/2)", "0"),
        ("binomcdf(-.1,10,1/2)", "0"), ("binomcdf(11,10,1/2)", "1"),
        ("poissoncdf(-.1,2)", "0"), ("poissonpmf(-1,2)", "0"),
        ("poissoncdf(3,2) as exact", "19/(3*e^2)"), ("poissoncdf(3.9,2) as exact", "19/(3*e^2)"),
        ("poissoncdf(pi,2) as exact", "19/(3*e^2)"),
        ("poissonpmf(2,2) as exact", "2/(e^2)"),
        ("binompmf(3,10,1/2)+binomcdf(2,10,1/2)", "11/64"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == copy && result.status.successful, Comment(rawValue: source))
        #expect(result.metadata.retainedFidelity == .exact)
    }
    for source in ["binompmf(1.5,10,1/2)", "binomcdf(3,2.5,1/2)", "binompmf(3,-1,1/2)",
                   "binompmf(0,0,1.5)", "binomcdf(-1,10,-1/2)", "binompmf(1,10,1+1e-100)",
                   "poissonpmf(1.5,2)", "poissoncdf(-1,-1)", "poissonpmf(0,inf)",
                   "poissoncdf(interval(1,2),2)", "binomcdf(1,2,1/2,0)"] {
        let invalid = await resolver.evaluate(EvaluationInput(source))
        #expect(invalid.status.validity == .invalidInput && invalid.view == nil, Comment(rawValue: source))
    }
    for source in ["binomcdf(5,10001,1/2)", "binompmf(1,10000,1/1000)", "poissoncdf(10000,1)",
                   "poissonpmf(2,10000001)"] {
        let capped = await resolver.evaluate(EvaluationInput(source))
        #expect(capped.status.info?.code == "size-limit" && capped.view == nil, Comment(rawValue: source))
    }
    let admitted = await resolver.evaluate(EvaluationInput("binomcdf(5000,10000,1/2)"))
    #expect(admitted.view?.text == "≈ 0.503989" && admitted.metadata.retainedFidelity == .exact)
    #expect(admitted.selected == .decimal && admitted.rowForms.contains(.fraction))

    let nearOne = await resolver.evaluate(EvaluationInput("binomcdf(4999,10000,1e-20*exp(1))"))
    #expect(nearOne.view?.text == "≈ 1" && nearOne.view?.copyText == "≈ 1")
    #expect(nearOne.metadata.retainedFidelity == .rounded && !nearOne.rowForms.contains(.exact))
}

@Test func poissonEstimateKeepsItsFidelityThroughFormsAndReplay() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let estimate = await resolver.evaluate(EvaluationInput("poissoncdf(9999,10000)"))
    #expect(estimate.view?.text == "≈ 0.49867" && estimate.view?.copyText == "≈ 0.49867")
    #expect(estimate.metadata.retainedFidelity == .estimate && estimate.view?.displayFidelity == .estimate)
    #expect(estimate.rowForms == [.decimal, .latex, .code])
    let exact = await resolver.view(FormRequest(.exact), of: estimate)
    #expect(exact.selected == .decimal && exact.status.info?.code == "form-not-applicable")
    let latex = await resolver.view(FormRequest(.latex), of: estimate)
    #expect(latex.view?.copyText?.hasPrefix(#"\approx "#) == true)

    let value = try #require(estimate.value)
    let payload = ResultClipboard.Payload(v: 1, value: try #require(value.snapshot), conditions: [], fidelity: .estimate,
                                          interpretation: .init(expression: "poissoncdf(9999,10000)", degrees: false, caretIsXOR: false),
                                          form: .decimal)
    let replay = try #require(await engine.replay(payload))
    #expect(replay.retainedFidelity == .estimate && replay.native?.distribution == true)
    let composed = await engine.evaluate("ans+1", bindings: ["ans": value], canonical: true)
    #expect(composed.retainedFidelity == .estimate)
}

@Test func distributionReplayCoversLargeFractionsAndTinyEstimates() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for (source, fidelity) in [
        ("binompmf(10000,10000,1/4)", Fidelity.exact),
        ("poissoncdf(9999,10000000)", Fidelity.estimate),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.retainedFidelity == fidelity && result.view?.copyText?.hasPrefix("≈ ") == true)
        let payload = ResultClipboard.Payload(
            v: 1, value: try #require(result.value?.snapshot), conditions: [], fidelity: fidelity,
            interpretation: .init(expression: source, degrees: false, caretIsXOR: false),
            form: .decimal, automaticRule: .measurement)
        let restored = try #require(await engine.replay(payload))
        #expect(restored.retainedFidelity == fidelity && restored.native?.distribution == true)
    }
}

@Test func cancelledDistributionCannotPublishAValue() async {
    let (entered, crossing) = AsyncStream.makeStream(of: Void.self)
    let resume = DispatchSemaphore(value: 0)
    let resolver = Resolver(engine: Engine(observeNative: { operation in
        guard operation == .evaluate else { return }
        crossing.yield()
        resume.wait()
    }))
    let task = Task { await resolver.evaluate(EvaluationInput("binomcdf(4999,10000,1/3)")) }
    var entries = entered.makeAsyncIterator()
    _ = await entries.next()
    task.cancel()
    resume.signal()
    let stopped = await task.value
    #expect(stopped.status.request == .cancelled && stopped.value == nil && stopped.view == nil)
}
