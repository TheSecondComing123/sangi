import CQalc
import Foundation
import Synchronization
import Testing
@testable import Sangi

@Test func primeBoundsAreStrictForCallsAndPhrases() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("nextprime(97)", "101"), ("prevprime(97)", "89"),
        ("prime after 97", "101"), ("prime before 97", "89"),
        ("nextprime(2)", "3"), ("nextprime(-10)", "2"), ("prevprime(2.5)", "2"),
        ("prime before 100", "97"), ("2+nextprime(97)", "103"),
        ("nth prime 10", "29"), ("nthprime(100000)", "1299709"),
        ("1+isprime(2^127-1)", "2"), ("if(0,isprime(2^127-1),42)", "42"),
    ] {
        #expect(await resolver.evaluate(EvaluationInput(source)).view?.text == expected, Comment(rawValue: source))
    }
    let none = await resolver.evaluate(EvaluationInput("prevprime(2)"))
    #expect(none.status.validity == .undefined && none.view == nil)
    #expect(await resolver.evaluate(EvaluationInput("nthprime(100001)")).status.info?.code == "size-limit")
}

@Test func factorKeepsSignAndProofStatus() async throws {
    let resolver = Resolver()
    let negative = await resolver.evaluate(EvaluationInput("factor(-360)"))
    #expect(negative.view?.text == "−2³ ⋅ 3² ⋅ 5" && negative.metadata.coverage == .complete)
    #expect(negative.metadata.retainedFidelity == .exact)
    #expect(await resolver.evaluate(EvaluationInput("factor(360)+1")).view?.text == "361")
    #expect(await resolver.evaluate(EvaluationInput("factor(0)")).status.info?.message == "Zero has no prime factorization")
    let symbolic = await resolver.evaluate(EvaluationInput("prime factors of x^2-1"))
    #expect(symbolic.selected != .factored && symbolic.status.info?.message == "Factored needs a whole number")

    let prime = await resolver.evaluate(EvaluationInput("isprime(2^521-1)"))
    #expect(prime.view?.text == "true" && prime.metadata.coverage == .complete && prime.metadata.kind == .boolean)
    let composite = await resolver.evaluate(EvaluationInput("isprime(318665857834031151167461)"))
    #expect(composite.view?.text == "false" && composite.metadata.coverage == .complete)

    let hold = FlintHold(1)
    defer { hold.release() }
    let pending = Task { await Engine().evaluate("factor(-2*(2^512+1))", form: .factors, hold: hold) }
    try #require(await hold.reached())
    hold.expire()
    let partial = await pending.value
    #expect(partial.stopped && partial.text == "−2 ⋅ …" && partial.note == "155")
    #expect(partial.checkpoint != nil || partial.resumable)
    hold.release()
    try #require(await hold.reached(finished: true))
}

@Test func bezoutIdentityAndTruncatedDivision() async throws {
    let operations = Mutex(0)
    let resolver = Resolver(engine: Engine(observeNative: { _ in operations.withLock { $0 += 1 } }))
    for (a, b) in [(-18, 24), (30, 12), (18, -24), (0, 5), (5, 0), (0, 0)] {
        let answer = await resolver.evaluate(EvaluationInput("egcd(\(a),\(b))"))
        #expect(answer.selected == .bezout && answer.rowForms == [.bezout, .tuple])
        let before = operations.withLock { $0 }
        let tuple = await resolver.view(FormRequest(.tuple), of: answer)
        #expect(tuple.value === answer.value && operations.withLock { $0 } == before)
        guard case .integerResult(.sequence(let values))? = tuple.view?.tree else {
            Issue.record("Expected Bézout coefficients")
            continue
        }
        let integers = values.compactMap { Int($0.replacingOccurrences(of: "−", with: "-")) }
        try #require(integers.count == 3)
        let g = integers[0]
        #expect(g >= 0 && g == a * integers[1] + b * integers[2])
        if g != 0 { #expect(a % g == 0 && b % g == 0) }
    }
    for (a, b) in [(-17, 5), (17, -5), (-17, -5), (17, 5)] {
        let q = await resolver.evaluate(EvaluationInput("div(\(a),\(b))")).view?.copyText
        let r = await resolver.evaluate(EvaluationInput("rem(\(a),\(b))")).view?.copyText
        #expect(q == String(a / b) && r == String(a % b))
    }
    #expect(await resolver.evaluate(EvaluationInput("-17 modulo 5")).view?.text == "3")
}

@Test @MainActor func crtRecomposesNonCoprimeCongruences() async throws {
    let resolver = Resolver()
    for (source, pair) in [
        ("crt([2,6;5,9])", "[14, 18]"),
        ("crt([-4,6;-13,9])", "[14, 18]"),
        ("crt([5,1;-1,3])", "[2, 3]"),
        ("crt([14,18])", "[14, 18]"),
    ] {
        let answer = await resolver.evaluate(EvaluationInput(source))
        #expect(answer.selected == .congruence && answer.rowForms == [.congruence, .pair])
        let alternate = await resolver.view(FormRequest(.pair), of: answer)
        #expect(alternate.view?.copyText == pair && alternate.value === answer.value)
        let copied = try #require(answer.view?.copyText)
        #expect(await resolver.evaluate(EvaluationInput(copied)).view?.copyText == copied)
    }
    let bad = await resolver.evaluate(EvaluationInput("crt([0,2;1,2;2,0])"))
    #expect(bad.status.validity == .invalidInput && bad.metadata.coverage != .provedEmpty)
    let model = BarModel()
    model.input = "crt([0,2;0,2])"
    await model.waitForEvaluation()
    #expect(model.answer == "x ≡ 0 (mod 2)")
    model.input = "crt([0,2;1,2])"
    await model.waitForEvaluation()
    #expect(model.status == .info("No common solution") && model.answer.isEmpty && !model.canCopy)
}

@Test func integerSquareRootBoundsHoldExactly() async {
    let resolver = Resolver()
    let below = await resolver.evaluate(EvaluationInput("isqrt(10^100-1)"))
    let above = await resolver.evaluate(EvaluationInput("isqrt(10^100+1)"))
    #expect(below.view?.text == String(repeating: "9", count: 50))
    #expect(above.view?.text == "1" + String(repeating: "0", count: 50))
    #expect(below.metadata.retainedFidelity == .exact && above.metadata.retainedFidelity == .exact)
    #expect(await resolver.evaluate(EvaluationInput("isqrt(0)")).view?.text == "0")
    #expect(await resolver.evaluate(EvaluationInput("isqrt(-1)")).status.validity == .invalidInput)
    #expect(await resolver.evaluate(EvaluationInput("isqrt(4.5)")).status.validity == .invalidInput)
    #expect(await resolver.evaluate(EvaluationInput("integer square root of 27")).view?.text == "5")
    #expect(await resolver.evaluate(EvaluationInput("is 36 a perfect square?")).view?.text == "true")
    #expect(await resolver.evaluate(EvaluationInput("issquare(-4)")).view?.text == "false")
    #expect(await resolver.evaluate(EvaluationInput("1+issquare(10^100)")).view?.text == "2")
}

@Test func largeCompositeBinomialResidueRefusesBeforeAllocation() async {
    let resolver = Resolver()
    let before = qalc_flint_started()
    let rejected = await resolver.evaluate(EvaluationInput("nCr(10^12,5*10^11) mod 1000000008"))
    #expect(rejected.status.info?.code == "size-limit" && rejected.view == nil)
    #expect(qalc_flint_started() == before)
    #expect(await resolver.evaluate(EvaluationInput("nCr(1e6,5e5) mod 1e9+8")).view?.text == "959178528")
    #expect(await resolver.evaluate(EvaluationInput("nCr(5,2) mod 6")).view?.text == "4")
}

@Test func primeProofRequiredForFastBinomialPath() async {
    let resolver = Resolver()
    let proved = "(2^127-1)"
    let unproved = "(2^1279-1)"
    #expect(await resolver.evaluate(EvaluationInput("nCr(2*\(proved),\(proved)) mod \(proved)")).view?.text == "2")
    let rejected = await resolver.evaluate(EvaluationInput("nCr(2*\(unproved),\(unproved)) mod \(unproved)"))
    #expect(rejected.status.info?.code == "size-limit" && rejected.view == nil)
    let small = await resolver.evaluate(EvaluationInput("nCr(5,2) mod \(unproved)"))
    #expect(small.view?.text == "10" && small.status.info == nil && small.slot == "Modulus is a probable prime")
}

@Test func modularBinomialReleasesCalculatorAndCancels() async throws {
    let hold = FlintHold(1)
    defer { hold.release() }
    let engine = Engine()
    let pending = Task { await engine.evaluate("nCr(1e6,5e5) mod 1e9+8", hold: hold) }
    try #require(await hold.reached())
    #expect(await engine.evaluate("2+3").text == "5")
    pending.cancel()
    let stopped = await pending.value
    #expect(stopped.stopped && stopped.text.isEmpty)
    hold.release()
    try #require(await hold.reached(finished: true))
}

@Test func modularNegativeExponentRequiresUnit() async {
    let resolver = Resolver()
    for (source, answer) in [("pow(3,-1,7)", "5"), ("powmod(3,-2,7)", "4"), ("inv(3,1)", "0"), ("powmod(3,-3,1)", "0")] {
        #expect(await resolver.evaluate(EvaluationInput(source)).view?.text == answer, Comment(rawValue: source))
    }
    for source in ["pow(3,-2,9)", "1+powmod(3,-3,9)", "inv(3,9)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .undefined && result.status.info?.message == "3 has no inverse mod 9")
    }
    for source in ["powmod(3,2,-7)", "powmod(3,2,0)", "inv(3,-7)", "inv(3,0)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.status.info?.message == "Modulus must be positive")
    }
}

@Test func resultBoundsRefuseBeforeDispatch() async {
    let resolver = Resolver()
    for source in ["isqrt(2^4096)", "issquare(2^4096)", "isprime(2^1024+1)", "divisors(2^65)",
                   "factorial(250001)", "250001!", "nPr(10^9,10^9)", "nCr(10^12,5*10^11)", "powmod(2,2^4096,7)"] {
        let before = qalc_flint_started()
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.info?.code == "size-limit" && result.view == nil, Comment(rawValue: source))
        #expect(qalc_flint_started() == before, Comment(rawValue: source))
    }
    #expect(await resolver.evaluate(EvaluationInput("divisors(-1)")).view?.text == "[1]")
    #expect(await resolver.evaluate(EvaluationInput("nPr(10^9,0)")).view?.text == "1")
}

@Test func unprovedComparisonHasNoAnswer() async {
    let resolver = Resolver()
    for source in ["interval(-1,1)>0", "interval(-1,1)==0", "≈ 1 == 1",
                   "pi == 3.14159265358979323846264338327950288419716939937510"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .boolean)
        #expect(result.view == nil && result.value == nil && result.rowForms.isEmpty)
        #expect(result.status.validity == .valid && result.status.request == .completed)
        #expect(result.status.info?.code == "undecidable-comparison")
        #expect(result.status.info?.message == "Can't decide: too close to call at 50 digits")
    }
}

@Test func bitAndBooleanKindsNeverConflate() async {
    let resolver = Resolver()
    for source in ["3<5", "0.1+0.2=0.3", "is 2^61-1 prime", "is 2^61-1 prime?",
                   "sqrt(2) < 1.42", "sin(1) < 0.85", "interval(1,2)>0",
                   "1<2<3", "1<2 && 3<4", "sin(1)==sin(1)", "sin(x)==sin(x)", "ln(2)==ln(2)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .boolean && result.view?.text == "true", Comment(rawValue: source))
        #expect(result.rowForms == [.boolean, .number])
        let number = await resolver.view(FormRequest(.number), of: result)
        #expect(number.view?.copyText == "1" && number.value === result.value)
    }
    for source in ["0 & 1", "0 | 1", "xor(3,2)", "1<<0"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.kind == .integer && result.rowForms == [.exact, .hex, .binary, .factored],
                Comment(rawValue: source))
    }
}

@Test func invalidOperandsBeatReflexiveEquality() async {
    let resolver = Resolver()
    for operand in ["0/0", "1/0", "mod(1,0)", "tan(pi/2)", "1+tan(pi/2)", "0*atan2(0,0)", "5 m + 3 kg"] {
        let source = "(\(operand)) == (\(operand))"
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .undefined, Comment(rawValue: source))
        #expect(result.view?.text == "undefined" && result.value == nil && result.rowForms.isEmpty)
    }
}

@Test func certifiedComparisonRespectsAngleSettings() async {
    let resolver = Resolver()
    var degrees = MathOptions()
    degrees.degrees = true
    for (source, expected) in [("sin(1) < 0.02", "true"), ("sin(1 rad) < 0.02", "false")] {
        let result = await resolver.evaluate(EvaluationInput(source, math: degrees))
        #expect(result.view?.text == expected, Comment(rawValue: source))
    }
}
