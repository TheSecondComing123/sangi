import Foundation
import Testing
@testable import Sangi

@Test(arguments: [
    ("det([a,b;c,d])", "ad − bc"),
    ("det([[d]])", "d"),
    ("transpose([m])", "[m]"),
    ("transpose([1 m; 2 s])", "[1  2; m  s]"),
    ("transpose([1 m,2])", "[(1 m); 2]"),
    ("conjtranspose([a,b;c,d])", "[a  c; b  d]"),
    ("adj([a,b;c,d])", "[d  −b; −c  a]"),
    ("cofactor([a,b;c,d],1,1)", "d"),
    ("trace([a,b;c,d])", "a + d"),
    ("dot([m],[m])", "m²"),
    ("dot product of [a,b] and [c,d]", "ac + bd"),
    ("cross([a,b,c],[d,e,f])", "[(bf − ec)  (cd − af)  (ea − bd)]"),
    ("norm([m])", "|m|"),
    ("magnitude of [m]", "|m|"),
    ("norm([3 m,4 m])", "5 m"),
    ("kron([a,b],[c,d])", "[ac  ad  bc  bd]"),
    ("vector(a,b,c,d)", "[a  b  c  d]"),
    ("matrix(1,2,vector(m,s))", "[m  s]"),
    ("eig([a,0;0,d])", "[a  d]"),
    ("distance from (m,0) to (m,1)", "1"),
    ("hypot(a,b)", "√(a² + b²)"),
    ("degree((m+1)^3,m)", "3"),
    ("coeff((m+1)^3,2,m)", "3"),
    ("genvector(m,1,3,3,m)", "[1  2  3]"),
    ("quotient(m^2-1,m-1)", "m + 1"),
    ("remainder(m^2+1,m-1)", "2"),
    ("gcd(m^3-m,m^2-1)", "m² − 1"),
    ("lcm(m^2-1,m-1)", "m² − 1"),
])
func showcaseContextualOperands(_ input: String, _ expected: String) async {
    let result = await Resolver().evaluate(EvaluationInput(input))
    #expect(result.view?.text == expected, Comment(rawValue: input))
}

@Test(arguments: [
    "rref([a,b;c,d])", "rank([a,b;c,d])", "nullspace([a,b;c,d])",
    "charpoly([a,b;c,d],m)", "linsolve([a,b;c,d],[m,s])",
    "eig([a,b;c,d])", "inv([a,b;c,d],7)", "pow([a,b;c,d],2,7)",
])
func showcaseSymbolicInputsToRationalOnlyOperations(_ input: String) async {
    let result = await Resolver().evaluate(EvaluationInput(input))
    #expect(result.view == nil && result.status.info?.message.contains("unit") != true, Comment(rawValue: input))
    #expect(result.status.info?.message != nil)
}

@Test func showcaseInverseRetainsDeterminant() async throws {
    let resolver = Resolver()
    for source in ["inv([a,b;c,d])", "inverse of [a,b;c,d]", "inv(transpose([a,b;c,d]))", "inv(matrix(2,2,[a,b,c,d]))"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .matrix && result.view?.displayFidelity == .exact)
        let condition = try #require(result.metadata.conditions.first)
        #expect(condition.predicate.expression == "a * d - b * c" && !condition.vanished)
        #expect(result.view?.copyText?.contains("a*d - b*c") == true)
    }
    for source in ["inv(2*[a,b;c,d])", "inv([a,b;c,d]+[0,0;0,0])", "inv([a,b;c,d]^2)"] {
        let computed = await resolver.evaluate(EvaluationInput(source))
        #expect(computed.view != nil && !computed.metadata.conditions.isEmpty, Comment(rawValue: source))
    }
    let singleton = await resolver.evaluate(EvaluationInput("inv([[m]])"))
    #expect(singleton.metadata.conditions.first?.predicate.symbol == "m")

    let engine = Engine()
    let inverse = try #require(await engine.evaluate("inv([a,0;0,1])", captureValue: true).value)
    let invalid = await engine.evaluate("replace(ans,a,0)", bindings: ["ans": inverse], canonical: true)
    #expect(invalid.message == "Undefined" && invalid.text.isEmpty)
}

@Test(arguments: [
    ("sum(1/k^2, k, 1, inf)", "pi^2/6"),
    ("sum(1/2^k, k, 0, inf)", "2"),
    ("sum(1/k!, k, 0, inf)", "e"),
    ("sum(1/k^4, k=2..infinity)", "pi^4/90 - 1"),
    ("sum(3*(-1/2)^k,k,1,inf)", "-1"),
    ("limit((1+1/n)^n, n, inf)", "e"),
    ("limit((1-2/n)^(3*n),n,inf)", "1/(e^6)"),
    ("limit(sin(x)/x, x, 0)", "1"),
    ("limit((x^2-1)/(x-1), x, 1)", "2"),
    ("limit(1/x, x, 0, +)", "inf"),
    ("lim(1/x,x,0,−)", "-inf"),
    ("sqrt(5+2sqrt(6))", "sqrt(3) + sqrt(2)"),
])
func showcaseExactCalculations(_ input: String, _ expected: String) async {
    let result = await Resolver().evaluate(EvaluationInput(input))
    #expect(result.view?.copyText == expected && result.view?.displayFidelity == .exact, Comment(rawValue: input))
}

@Test func showcaseInfiniteSeriesRejectUnprovedTails() async {
    let resolver = Resolver()
    let harmonic = await resolver.evaluate(EvaluationInput("sum(1/k, k, 1, inf)"))
    #expect(harmonic.view == nil && harmonic.status.info?.code == "divergent")
    for input in ["sum(sin(k)/k,k,1,inf)", "sum((k/k)/2^k,k,0,inf)",
                  "sum(1/(k-1)*((k-1)/2^k),k,0,inf)", "sum(k^0/2^k,k,0,inf)",
                  "sum(k^(1-1)/2^k,k,0,inf)", "sum((k-3)^(-2+1)*(k-3)/2^k,k,0,inf)"] {
        let result = await resolver.evaluate(EvaluationInput(input))
        #expect(result.view == nil && result.status.validity == .unsupported, Comment(rawValue: input))
    }
    let otherPoint = await resolver.evaluate(EvaluationInput("limit((1+x)^(1/x),x,pi)"))
    #expect(otherPoint.view?.copyText != "e")
}

@Test func showcaseIntegerChipsFollowProvenance() async throws {
    let resolver = Resolver()
    let comparison = await resolver.evaluate(EvaluationInput("e^(i*pi)+1 = 0"))
    #expect(comparison.view?.text == "true" && comparison.rowForms == [.boolean, .number])
    for source in ["0", "1", "-1", "e^(i*pi)+1", "sin(pi)+5", "x-x+5", "10+sum(cos(pi),k,1,2)", "log10(1)+7", "sec(0)+7", "erfc(0)+7"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .integer && result.rowForms == [.exact, .latex], Comment(rawValue: source))
        #expect(result.namedForms.isEmpty, Comment(rawValue: source))
    }
    let integer = await resolver.evaluate(EvaluationInput("2+3"))
    #expect(integer.rowForms == [.exact, .hex, .binary, .factored])
    let explicit = await resolver.evaluate(EvaluationInput("e^(i*pi)+10 as signed 8-bit binary"))
    #expect(explicit.selected == .exact && explicit.status.info?.code == "form-not-applicable")
    let derived = await resolver.evaluate(EvaluationInput("sin(pi)+5"))
    let snapshot = try #require(derived.value?.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .exact,
                                          interpretation: .init(expression: "sin(pi)+5", degrees: false, caretIsXOR: false),
                                          form: .exact)
    let engine = Engine()
    let restored = try #require(await engine.restore(payload))
    let replayed = await engine.evaluate("ans+1", bindings: ["ans": restored], canonical: true)
    #expect(replayed.text == "6" && replayed.native?.offers.derivedInteger == true)
}

@Test @MainActor func showcaseTypesetReadingPreservesSymbolsAndConnectors() async {
    let resolver = Resolver()
    let solve = "solve y=m*x+b for x"
    let engine = Engine()
    let solved = await engine.evaluate(solve, canonical: true)
    let input = InputSyntax(solve, wordSpans: solved.wordSpans)
    #expect(solved.text == "x = (y − b) ∕ m")
    #expect(input.nodes.contains(.variable("m")) && !input.nodes.contains(.unit("m")))

    let logs = await engine.evaluate("condense(ln(m)+ln(n))", canonical: true)
    #expect(!logs.isQuantity && logs.text.contains("ln(m)"))
    let rationalized = await engine.evaluate("rationalize(1/(sqrt(m)+1))", canonical: true)
    #expect(!rationalized.isQuantity && !rationalized.conditions.isEmpty)
    let plot = await engine.evaluate("plot m^2", canonical: true)
    #expect(plot.wordSpans.contains { $0.kind == .symbol })

    let differential = "d/dm m^2"
    let evaluatedDifferential = await engine.evaluate(differential, canonical: true)
    #expect(InputSyntax(differential, wordSpans: evaluatedDifferential.wordSpans).hasFormatting)

    let call = "diff(m^2,m)"
    let derivative = await engine.evaluate(call, canonical: true)
    let annotated = derivative.wordSpans.filter { $0.kind == .symbol }
    #expect(annotated.map { (call as NSString).substring(with: $0.range) } == ["m", "m"])

    let source = "(x^4+5x^3+6x^2)/(x^2-1) as long division"
    let division = await resolver.evaluate(EvaluationInput(source))
    let reading = await engine.evaluate(source, canonical: true)
    let typeset = InputSyntax(source, wordSpans: reading.wordSpans)
    #expect(division.selected == .longDivision)
    #expect(typeset.nodes.contains { if case .divide = $0 { true } else { false } })
    #expect(typeset.nodes.contains(.formWord("long division")))

    let radical = await resolver.evaluate(EvaluationInput("sqrt(3+2sqrt(2))"))
    #expect(radical.selected == .exact && radical.view?.text == "1 + √2")
    let fraction = await resolver.evaluate(EvaluationInput("(1+sqrt(5))/2 as continued fraction"))
    #expect(fraction.view != nil && fraction.status.info?.message == "Continued fraction is not available yet")
}
