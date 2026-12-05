import Foundation
import Testing
@testable import Sangi

@Test func derivativeCallsUseTheSameBinderScope() async {
    let resolver = Resolver()
    for name in ["diff", "derivative", "differentiate"] {
        let result = await resolver.evaluate(EvaluationInput("\(name)(m^2,m)"))
        #expect(result.view?.copyText == "2*m", Comment(rawValue: name))
        let point = await resolver.evaluate(EvaluationInput("\(name)(m^2,m,1,4)"))
        #expect(point.view?.copyText == "8", Comment(rawValue: name))
    }
}

@Test(arguments: [
    ("sum((-2)^(-n),n,0,inf)", "2/3"),
    ("sum(1/(-2)^n,n,1,inf)", "-1/3"),
    ("sum(2^(-2*n-1),n,0,inf)", "2/3"),
    ("sum(4^(-n)+2^(-2*n-1),n,0,inf)", "2"),
    ("sum(1/2^n+1/3^n,n,0,inf)", "7/2"),
    ("sum(2^n/(-3)^n,n,0,inf)", "3/5"),
    ("sum(0^n,n,1,inf)", "0"),
])
func infiniteGeometricSumsNormalizeEquivalentPowers(_ input: String, _ expected: String) async {
    let answer = await Resolver().evaluate(EvaluationInput(input))
    #expect(answer.view?.copyText == expected)
    #expect(answer.view?.displayFidelity == .exact)
}

@Test func infiniteRangesSeparateDivergenceFromUnsupportedModels() async {
    let resolver = Resolver()
    for source in ["sum(2^(-n)+(-1)^n,n,0,inf)", "integral(1/x,x,1,inf)",
                   "integral(2/(x-1),x,2,inf)", "integral(x^2,x,-inf,inf)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view == nil && result.status.info?.code == "divergent", Comment(rawValue: source))
    }
    let product = await resolver.evaluate(EvaluationInput("product(1-1/n^2,n,2,inf)"))
    #expect(product.view == nil && product.status.validity == .unsupported)
}

@Test func finiteRangeRetainsEachParameterizedPole() async throws {
    let resolver = Resolver()
    for (source, value) in [
        ("sum((x-k)/(x-k),k=1..3)", "3"),
        ("product((x-k)/(x-k),k=1..gcd(6,9))", "1"),
        ("sum(sum((x-k)/(x-k),k=1..n),n=1..3)", "6"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText?.hasPrefix("\(value)  (") == true, Comment(rawValue: source))
        #expect(result.metadata.conditions.count == 3, Comment(rawValue: source))
        let snapshot = try #require(result.value)
        let engine = Engine()
        let denied = await engine.evaluate("replace(ans,x,2)", bindings: ["ans": snapshot], canonical: true)
        #expect(denied.message == "Undefined" && denied.text.isEmpty)
    }
    let empty = await resolver.evaluate(EvaluationInput("sum((x-k)/(x-k),k=3..1)"))
    #expect(empty.view?.copyText == "0" && empty.metadata.conditions.isEmpty)
    let badTerm = await resolver.evaluate(EvaluationInput("sum(ln(k)-ln(k),k=0..2)"))
    #expect(badTerm.view == nil && badTerm.status.validity == .undefined)
}

@Test func symbolicDefiniteIntegralsCannotIntroduceUnprovedParameterPoles() async {
    let resolver = Resolver()
    for source in ["integral(exp(-a*x),x,0,1)", "1+integral(exp(-a*x),x,0,1)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view == nil && result.status.validity == .unsupported, Comment(rawValue: source))
    }
    let authored = await resolver.evaluate(EvaluationInput("integral(x/a,x,1,2)"))
    #expect(authored.view?.copyText == "3/(2*a)")
    #expect(authored.metadata.conditions.first?.predicate.symbol == "a")
    let regular = await resolver.evaluate(EvaluationInput("integral(exp(-0*x),x,0,1)"))
    #expect(regular.view?.copyText == "1")
}

private let specialAngleCases: [(String, Double)] = [
    ("cos(pi/5)", cos(Double.pi / 5)),
    ("sin(pi/8)", sin(Double.pi / 8)),
    ("cos(pi/8)", cos(Double.pi / 8)),
    ("sin(pi/10)", sin(Double.pi / 10)),
    ("cos(pi/10)", cos(Double.pi / 10)),
    ("sin(pi/5)", sin(Double.pi / 5)),
    ("tan(pi/5)", tan(Double.pi / 5)),
    ("tan(pi/10)", tan(Double.pi / 10)),
    ("sin(-3*pi/10)", sin(-3 * Double.pi / 10)),
    ("cos(13*pi/8)", cos(13 * Double.pi / 8)),
    ("tan(4*pi/5)", tan(4 * Double.pi / 5)),
    ("sin(18 deg)", sin(Double.pi / 10)),
    ("2+cos(pi/5)", 2 + cos(Double.pi / 5)),
    ("sum(cos(pi/5),k=1..2)", 2 * cos(Double.pi / 5)),
]

@Test(arguments: specialAngleCases)
func specialAnglesRetainExactRadicals(_ source: String, _ expected: Double) async throws {
    let resolver = Resolver()
    let exact = await resolver.evaluate(EvaluationInput(source))
    #expect(exact.selected == .exact && exact.view?.displayFidelity == .exact)
    let decimal = await resolver.view(FormRequest(.decimal, parameter: .places(12)), of: exact)
    let text = try #require(decimal.view?.copyText)
    let normalized = text.replacingOccurrences(of: "≈ ", with: "").replacingOccurrences(of: "−", with: "-")
    let shown = try #require(Double(normalized))
    #expect(abs(shown - expected) < 1e-11)
}

@Test func specialAnglesHonorDegreeSettingAndExplicitRadians() async {
    var settings = MathOptions()
    settings.degrees = true
    let resolver = Resolver()
    let fromDegrees = await resolver.evaluate(EvaluationInput("sin(18)", math: settings))
    let fromRadians = await resolver.evaluate(EvaluationInput("sin((pi/10)*rad)", math: settings))
    #expect(fromDegrees.view?.copyText == fromRadians.view?.copyText)
    #expect(fromDegrees.view?.displayFidelity == .exact && fromRadians.view?.displayFidelity == .exact)
}
