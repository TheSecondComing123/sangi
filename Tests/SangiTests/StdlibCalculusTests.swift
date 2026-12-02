import Foundation
import Synchronization
import Testing
@testable import Sangi

@Test func binderOrderUsesPositionThenFreeNames() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("sum(2,x,1,4)", "8"), ("sum(2,1,4,x)", "8"),
        ("sum(k^2,k,1,10)", "385"), ("sum(k^2,1,10,k)", "385"),
        ("sum(k^2, k = 1..10)", "385"), ("Σ k², k=1..10", "385"),
        ("sum of k^2, k=1..10", "385"), ("Σ k², k=1..10 > 10", "true"),
        ("sum(sum(k,k=1..3), k=1..2)", "12"),
        ("sum(sum(k,j=1..k), k=1..3)", "14"),
        ("sum(2kx,k=1..3)", "12x")
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == expected, Comment(rawValue: source))
    }
    #expect(Reading.assignment(in: "a = Σ k², k=1..10")?.name == "a")
    #expect(Reading("π/6").diagnostic == nil)
    #expect(Reading("σ(12)").diagnostic == nil)
    #expect(Reading("Σ k, k=1...10").diagnostic?.code == "binder-ambiguous")
    #expect(Reading("sum(k^2, k=1..").unfinished)
}

@Test func productMatchesSumBinderPolicy() async {
    let resolver = Resolver()
    for source in ["product(k,k,1,5)", "product(k,1,5,k)", "product(k,k=1..5)", "Π k, k=1..5"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == "120", Comment(rawValue: source))
    }
    let ambiguous = await resolver.evaluate(EvaluationInput("product(2,k,1,n)"))
    #expect(ambiguous.status.info?.code == "binder-ambiguous")
    #expect(ambiguous.status.info?.message == "Write product(f, k=a..b)")
}

@Test func emptyRangesSkipUndefinedBodies() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("sum(1/(k-1),k,5,1)", "0"), ("product(1/(k-1),k,5,1)", "1"),
        ("sum(1/0,k=5..1) = 0", "true"),
        ("sum(fib(10^18),max(2,3),1,k)", "0"),
        ("sum(sum(matrix(33,33),j=k+1..k),k=1..2)", "0"),
        ("sum(sum(1/(n-n),j=k+1..k),k=1..2)", "0"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.text == expected, Comment(rawValue: source))
        #expect(result.metadata.conditions.isEmpty)
    }
    let undefined = await resolver.evaluate(EvaluationInput("sum(k/k,k=0..1)"))
    #expect(undefined.view == nil && undefined.status.validity == .undefined)
}

@Test func finiteSumAndProductMatchBoundedEnumeration() async {
    let resolver = Resolver()
    for lower in -3...3 {
        for upper in -2...4 {
            let terms = lower <= upper ? Array(lower...upper).map { $0 * $0 - 1 } : []
            let sum = await resolver.evaluate(EvaluationInput("sum(k^2-1,k=\(lower)..\(upper))"))
            let product = await resolver.evaluate(EvaluationInput("product(k^2-1,k=\(lower)..\(upper))"))
            #expect(sum.view?.copyText == String(terms.reduce(0, +)))
            #expect(product.view?.copyText == String(terms.reduce(1, *)))
        }
    }
    #expect(await resolver.evaluate(EvaluationInput("sum(k,k=1..10000)")).view?.copyText == "50005000")
    #expect(await resolver.evaluate(EvaluationInput("sum(k,k=1..10001)")).status.info?.code == "size-limit")
    #expect(await resolver.evaluate(EvaluationInput("product(k,k=1/2..3)")).status.validity == .invalidInput)
}

@Test func derivativeRetainsSourceDomainAndAngleConvention() async {
    let resolver = Resolver()
    let power = await resolver.evaluate(EvaluationInput("diff(x^x,x)"))
    #expect(power.view?.tree?.latex == #"x^{x}\left(\ln\left(x\right) + 1\right)"#)
    let cancelledPole = await resolver.evaluate(EvaluationInput("diff(x/x,x)"))
    #expect(cancelledPole.view?.copyText == "0  (x ≠ 0)")
    let tangent = await resolver.evaluate(EvaluationInput("diff(tan(x)-tan(x),x)"))
    #expect(tangent.view?.copyText == "0  (cos(x) ≠ 0)")
    for source in ["derivative of x^3", "differentiate(x^3,x)", "differentiate x^3 with respect to x"] {
        #expect(await resolver.evaluate(EvaluationInput(source)).view?.copyText == "3*x^2", Comment(rawValue: source))
    }
    let radians = await resolver.evaluate(EvaluationInput("diff(sin(x),x)"))
    var settings = MathOptions()
    settings.degrees = true
    let degrees = await resolver.evaluate(EvaluationInput("diff(sin(x),x)", math: settings))
    #expect(radians.view?.copyText == "cos(x)")
    #expect(degrees.view?.copyText == "(pi/180)*cos(x*deg)")
    #expect(degrees.view?.displayFidelity == .exact)
}

@Test func properImproperAndUnknownIntegralHaveDifferentStatus() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("integral(t^2,0,1)", "1/3"), ("integral(2,-1,2)", "6"),
        ("integral(x^2,1,0)", "-1/3"), ("integral(t^2,t,0,1)", "1/3"),
        ("integral(1/sqrt(x),0,1)", "2"), ("integral(1/(1+x^2),0,∞)", "pi/2"),
        ("integral(sin(x),0,pi)", "2"), ("integral(x^2,0,pi)", "pi^3/3"),
        ("integral(i,0,1)", "i"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == expected, Comment(rawValue: source))
        #expect(result.view?.displayFidelity == .exact)
        #expect(result.metadata.conditions.isEmpty)
    }
    let divergent = await resolver.evaluate(EvaluationInput("integral(1/x^2,0,1)"))
    #expect(divergent.status.validity == .undefined)
    #expect(divergent.status.info?.code == "divergent")
    #expect(divergent.status.info?.message == "Diverges at x = 0")
    #expect(divergent.view == nil)
    let unknown = await resolver.evaluate(EvaluationInput("integral(x*y,0,1)"))
    #expect(unknown.status.validity == .unsupported && unknown.view == nil)
}

@Test func otherSymbolicBoundsStillReportUnsupported() async {
    let resolver = Resolver()
    for source in ["sum(k^2,a,b,k)", "sum(k^2,k=1..(n+1))", "product(k,a,b,k)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .unsupported, Comment(rawValue: source))
        #expect(result.status.info?.code == "symbolic-bound")
    }
    #expect(Reading("sum(k^2,k,1,n)").expression == "sum(k^2, 1, n, k)")
    #expect(Reading("sum(k^2,a,b,k)").expression == "sum(k^2,a,b,k)")
}

@Test func quadratureEstimateKeepsNonCertifiedStatus() async {
    let resolver = Resolver()
    let numeric = await resolver.evaluate(EvaluationInput("integral(sin(x^3),0,1)"))
    #expect(numeric.metadata.retainedFidelity == .estimate)
    #expect(numeric.view?.displayFidelity == .estimate)
    #expect(numeric.view?.copyText == "≈ 0.233845245594")
    #expect(numeric.slot == "estimated error < 10⁻¹²")
    let decimal = await resolver.view(FormRequest(.decimal, parameter: .places(4)), of: numeric)
    #expect(decimal.view?.displayFidelity == .estimate)
    #expect(decimal.slot == "estimated error < 10⁻⁴")
}

@Test func gaussianDefiniteIntegralPreservesVerifiedErfForm() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let resolver = Resolver(engine: Engine(observeNative: { operation in calls.withLock { $0.append(operation) } }))
    let gaussian = await resolver.evaluate(EvaluationInput("integral(exp(-x^2),0,1)"))
    #expect(gaussian.rowForms == [.exact, .decimal, .latex])
    #expect(gaussian.view?.copyText == "sqrt(pi)*erf(1)/2")
    #expect(gaussian.metadata.retainedFidelity == .exact)
    #expect(gaussian.view?.displayFidelity == .exact)
    #expect(gaussian.estimatedError == nil && gaussian.slot == nil)

    let decimal = await resolver.view(FormRequest(.decimal), of: gaussian)
    #expect(decimal.view?.copyText == "≈ 0.746824132812")
    #expect(decimal.metadata.retainedFidelity == .exact)
    #expect(decimal.view?.displayFidelity == .rounded)
    #expect(decimal.estimatedError == nil && decimal.slot == nil)
    let latex = await resolver.view(FormRequest(.latex), of: gaussian)
    #expect(latex.view?.copyText == #"\frac{\sqrt{\pi}\operatorname{erf}\left(1\right)}{2}"#)
    #expect(calls.withLock { $0 } == [.evaluate, .format])

    let scaled = await resolver.evaluate(EvaluationInput("integral(3*exp(-4*t^2),t,0,1)"))
    #expect(scaled.view?.copyText == "(3/4)*sqrt(pi)*erf(2)")
    let reversed = await resolver.evaluate(EvaluationInput("integral(exp(-x^2),2,1)"))
    #expect(reversed.view?.copyText == "sqrt(pi)*erf(1)/2 - sqrt(pi)*erf(2)/2")
    let zero = await resolver.evaluate(EvaluationInput("integral(exp(-x^2),1,1)"))
    #expect(zero.view?.text == "0" && zero.view?.displayFidelity == .exact)
    let shifted = await resolver.evaluate(EvaluationInput("integral(exp(-x^2+2*x-1)/2,0,1) as decimal"))
    #expect(shifted.metadata.retainedFidelity == .exact && shifted.view?.copyText == "≈ 0.373412066406")
    let algebraicBound = await resolver.evaluate(EvaluationInput("integral(exp(-x^2),0,sqrt(2))"))
    #expect(algebraicBound.view?.copyText == "sqrt(pi)*erf(sqrt(2))/2")
    let remote = await resolver.evaluate(EvaluationInput("integral(exp(-x^2),100,101) as decimal"))
    #expect(remote.view?.copyText == "≈ 5.67713549818E−4346")
}

@Test func checkedQuadratureRetainsEstimateAndRejectsUndefinedInterval() async throws {
    let resolver = Resolver()
    let numeric = await resolver.evaluate(EvaluationInput("integral(sin(x^3),0,1)"))
    let raw = try #require(numeric.estimatedError.flatMap(Double.init))
    #expect(raw > 0 && raw < 1e-12)
    #expect(numeric.metadata.retainedFidelity == .estimate)
    let rounded = await resolver.view(FormRequest(.decimal, parameter: .places(4)), of: numeric)
    #expect(rounded.estimatedError == numeric.estimatedError)
    #expect(rounded.view?.copyText == "≈ 0.2338")
    #expect(rounded.slot == "estimated error < 10⁻⁴")
    let invalid = await resolver.evaluate(EvaluationInput("integral(sqrt(x)*cos(x),-1,1)"))
    #expect(invalid.view == nil && invalid.estimatedError == nil)
    #expect(invalid.status.validity == .unsupported || invalid.status.validity == .undefined)
}

@Test func quadratureRetainsEstimatedErrorAndRejectsPrincipalValueLeak() async {
    let resolver = Resolver()
    for source in ["integral(1/x,-1,1)", "integral(exp(-x^2)/(x-1),0,2)",
                   "integral(sin(x),-inf,inf)", "integral(ln(x)/(x-1),0,2)", "integral(x/(1+x^2),-inf,inf)",
                   "integral(1+sin((x-10^15)^3)/10^30,10^15+7/100,10^15+54/100)",
                   "integral(exp(-1000-x^4),0,1)"] {
        let answer = await resolver.evaluate(EvaluationInput(source))
        #expect(answer.view == nil && answer.estimatedError == nil, Comment(rawValue: source))
    }
    let tail = await resolver.evaluate(EvaluationInput("integral(exp(-x^2)*cos(x),0,inf)"))
    #expect(tail.view?.copyText == "≈ 0.690194223522")
    #expect(tail.view?.displayFidelity == .estimate && tail.estimatedError != nil)
    let rationalTail = await resolver.evaluate(EvaluationInput("integral(1/(1+x^4),0,inf)"))
    #expect(rationalTail.view?.copyText == "≈ 1.11072073454")
    let removable = await resolver.evaluate(EvaluationInput("integral(sin(x)/x,-1,1)"))
    #expect(removable.view?.copyText == "≈ 1.89216614073")
}

@Test func improperIntegralRequiresConvergenceProof() async {
    let resolver = Resolver()
    for source in [
        "integral(1/x,-1,1)", "integral((x^2-1)^(1-2),0,2)",
        "integral(1/x+x,-1,1)", "integral(exp(-ln(x)),0,1)", "integral(ln(-x),-1,1)",
        "integral(if(x>0.123456,if(x<0.123457,exp(-ln(x-0.123456)),0),0),0,1)"
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view == nil, Comment(rawValue: source))
        #expect(result.status.validity == .undefined || result.status.validity == .unsupported)
    }
    let undefined = await resolver.evaluate(EvaluationInput("integral(1/0,0,1)"))
    #expect(undefined.view == nil && undefined.status.validity == .undefined)
}

@Test func binderAmbiguityRequiresExplicitClauseWithoutMutation() async throws {
    let engine = Engine()
    let bound = await engine.evaluate("4", captureValue: true)
    let value = try #require(bound.value)
    let input = "sum(k^2,k,1,n)"
    let bindings = ["n": value]
    let result = await engine.evaluate(input, bindings: bindings)
    #expect(result.text == "30")
    #expect(result.diagnostic?.fix?.label == "Use binder clause")
    let fix = try #require(Reading(input).diagnostic?.fix)
    let span = try #require(Range(fix.range, in: input))
    let rewritten = input.replacingCharacters(in: span, with: fix.replacement)
    #expect(rewritten == "sum(k^2, k=1..n)")
    #expect(await engine.evaluate(rewritten, bindings: bindings).text == "30")
    for source in ["sum(2,x,1,n)", "sum(x+n,x,1,n)", "sum(sum(x,x=1..4),x,1,n)"] {
        let result = await engine.evaluate(source, bindings: bindings)
        #expect(result.diagnostic?.code == "binder-ambiguous", Comment(rawValue: source))
        #expect(result.diagnostic?.fix == nil)
        #expect(result.text.isEmpty)
    }
    #expect(await engine.evaluate("n", bindings: bindings).text == "4")
}
