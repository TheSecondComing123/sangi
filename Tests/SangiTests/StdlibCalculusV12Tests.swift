import Testing
@testable import Sangi

@Test func antiderivativeDifferentiatesOnOriginalConnectedDomain() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let result = await resolver.evaluate(EvaluationInput("∫ 1/x dx"))
    #expect(result.status.successful)
    let copy = try #require(result.view?.copyText)
    #expect(copy == "ln(abs(x)) + 'C'  (x ≠ 0)")
    #expect(result.view?.visibleConditions.map(\.text) == ["x ≠ 0"])
    let publicReplay = await resolver.evaluate(EvaluationInput(copy))
    #expect(publicReplay.status.successful && publicReplay.metadata.kind != .quantity)
    #expect(publicReplay.view?.visibleConditions.map(\.predicate) == result.view?.visibleConditions.map(\.predicate))
    #expect(publicReplay.view?.visibleConditions.map(\.text) == result.view?.visibleConditions.map(\.text))
    let recopied = try #require(publicReplay.view?.copyText)
    #expect(recopied.contains("'C'"))
    let secondReplay = await resolver.evaluate(EvaluationInput(recopied))
    #expect(secondReplay.status.successful && secondReplay.metadata.kind != .quantity)
    let primitive = try #require(result.value)
    let derivative = await engine.evaluate("diff(f,x)", bindings: ["f": primitive], captureValue: true)
    #expect(derivative.tree?.exactCopy(.plain) == "1/x")
    let retained = try #require(derivative.value)
    for (point, expected) in [("-2", "−1 ∕ 2"), ("2", "1 ∕ 2")] {
        let value = await engine.evaluate("replace(g,x,\(point))", bindings: ["g": retained])
        #expect(value.text == expected, Comment(rawValue: point))
    }
    let pole = await engine.evaluate("replace(f,x,0)", bindings: ["f": primitive])
    #expect(pole.message == "Undefined")
    let crossComponent = await engine.evaluate("replace(f,x,1)-replace(f,x,-1)", bindings: ["f": primitive])
    #expect(crossComponent.text.isEmpty && crossComponent.message == "Use one antiderivative value at a time")

    let latex = await resolver.view(FormRequest(.latex), of: result)
    #expect(latex.selected == .latex)
    #expect(latex.view?.copyText?.contains(#"\quad (x \neq 0)"#) == true)

    let cancelledPole = await resolver.evaluate(EvaluationInput("integrate x/x dt"))
    #expect(cancelledPole.view?.copyText == "'t' + 'C'  (x ≠ 0)")
    let shifted = await resolver.evaluate(EvaluationInput("integrate 1/(t-2) dt"))
    #expect(shifted.view?.copyText == "ln(abs('t' - 2)) + 'C'  (t − 2 ≠ 0)")
    let fresh = await resolver.evaluate(EvaluationInput("integrate C*x dx"))
    #expect(fresh.view?.copyText == "'C'*x^2/2 + 'C_1'")
    let binderCollision = await resolver.evaluate(EvaluationInput("integrate(2,C)"))
    #expect(binderCollision.view?.copyText == "2*'C' + 'C_1'")
    let nested = await resolver.evaluate(EvaluationInput("replace(integrate(1/x,x),x,-1)"))
    #expect(nested.status.validity == .unsupported && nested.view == nil)
    let empty = await resolver.evaluate(EvaluationInput("sum(integrate(x,x),k=5..1)"))
    #expect(empty.view?.text == "0")
    let scalar = try #require((await engine.evaluate("2", captureValue: true)).value)
    let bound = await engine.evaluate("integrate(a*x,x)", bindings: ["a": scalar], canonical: true)
    #expect(bound.tree?.exactCopy(.plain) == "x^2 + 'C'")
    let unknown = await resolver.evaluate(EvaluationInput("integrate(floor(x),x)"))
    #expect(unknown.status.validity == .unsupported)
    #expect(unknown.view == nil)
}

@Test func directionalLimitsReportDNEAndUnknownSeparately() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("limit(sin(x)/x,x,0)", "1"),
        ("limit((1-cos(x))/x^2,x,0)", "1 ∕ 2"),
        ("limit(sin(x)^2/x^2,x,0)", "1"),
        ("lim(1/x,x,0,LEFT)", "−∞"),
        ("limit(1/x,x,0,right)", "+∞"),
        ("limit(-1/(t-2)^2,t,2)", "−∞"),
        ("limit((2*x^2-2)/(x-1),x,1)", "4"),
        ("limit((x^2-1)/(x-1),x,1/3)", "4 ∕ 3"),
        ("limit((x+1)/(2*x+1),x,inf)", "1 ∕ 2"),
        ("lim(1+x^3,x,-inf)", "−∞"),
        ("limit(x^2,2)+limit(x^3,2,x)", "12"),
        ("sum(limit((x^2-1)/(x-1),x,1,right),x,1,2)", "4"),
        ("limit(1/θ,θ,0,right)", "+∞"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == expected, Comment(rawValue: source))
        #expect(result.status.successful)
        #expect(result.metadata.conditions.isEmpty)
    }

    let different = await resolver.evaluate(EvaluationInput("limit(1/x,x,0)"))
    #expect(different.status.successful && different.metadata.coverage == .complete)
    #expect(different.view == nil && different.value == nil)
    #expect(different.status.info?.code == "limit-does-not-exist")
    #expect(different.status.info?.message == "Limit does not exist")

    for source in ["limit(sqrt(x),x,0,left)", "limit(sqrt(x),x,0)", "limit(sin(1/x),x,0)"] {
        let unknown = await resolver.evaluate(EvaluationInput(source))
        #expect(unknown.status.validity == .unsupported, Comment(rawValue: source))
        #expect(unknown.view == nil && unknown.metadata.coverage == nil)
    }
    let badSide = await resolver.evaluate(EvaluationInput("limit(1/x,x,0,down)"))
    #expect(badSide.status.validity == .invalidInput)
    #expect(badSide.status.info?.message == "Use left or right for the limit direction")

    let oversized = await resolver.evaluate(EvaluationInput("limit(x^65,x,1)"))
    #expect(oversized.status.info?.code == "size-limit")
    #expect(oversized.view == nil)
}
