import CQalc
import Testing
@testable import Sangi

@Test func integerQuotientRemainderMatchesTruncation() async throws {
    let resolver = Resolver()
    for (a, b) in [(-17, 5), (17, -5), (-17, -5), (17, 5), (0, 7), (6, -3), (-2, 5)] {
        let result = await resolver.evaluate(EvaluationInput("idivrem(\(a),\(b))"))
        #expect(result.metadata.kind == .tuple && result.rowForms == [.tuple])
        #expect(result.view?.copyText == "[\(a / b), \(a % b)]")
        let same = await resolver.view(FormRequest(.tuple), of: result)
        #expect(same.value === result.value && same.view?.copyText == result.view?.copyText)
    }
    let wide = await resolver.evaluate(EvaluationInput("idivrem(2^127+9,2^64)"))
    #expect(wide.view?.copyText == "[9223372036854775808, 9]")
    let nested = await resolver.evaluate(EvaluationInput("total(idivrem(-17,5))"))
    #expect(nested.view?.copyText == "-5")
    let zero = await resolver.evaluate(EvaluationInput("idivrem(5,0)"))
    #expect(zero.status.validity == .undefined && zero.view == nil)
    for source in ["idivrem(3/2,2)", "idivrem(4,2 m)", "idivrem([3,4],2)", "idivrem(2^4096,1)"] {
        let invalid = await resolver.evaluate(EvaluationInput(source))
        #expect(invalid.status.validity == .invalidInput && invalid.view == nil, Comment(rawValue: source))
    }
    let polynomial = await resolver.evaluate(EvaluationInput("divrem(-17,5)"))
    #expect(polynomial.metadata.kind == .polynomial && polynomial.view?.copyText == "[-17/5, 0]")
}

@Test func nthRootUsesExactBounds() async {
    let resolver = Resolver()
    for (source, expected) in [
        ("iroot(28,3)", "3"), ("iroot(26,3)", "2"),
        ("iroot(-27,3)", "-3"), ("iroot(-28,3)", "-4"), ("iroot(-26,3)", "-3"),
        ("iroot(2^300-1,3)", "1267650600228229401496703205375"),
        ("iroot(2^300+1,3)", "1267650600228229401496703205376"),
        ("iroot(-17,1)", "-17"), ("iroot(0,2^79)", "0"),
        ("iroot(25,2^80)", "1"), ("iroot(-25,2^80+1)", "-2"),
        ("iroot(81,1+3)+1", "4"), ("isqrt(28)", "5"), ("issquare(36)", "true"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == expected && result.metadata.retainedFidelity == .exact, Comment(rawValue: source))
    }
    for source in ["iroot(-8,2)", "iroot(8,0)", "iroot(8,-3)", "iroot(8,3/2)", "iroot(8.5,3)", "iroot(2^4096,2)"] {
        let invalid = await resolver.evaluate(EvaluationInput(source))
        #expect(invalid.status.validity == .invalidInput && invalid.view == nil, Comment(rawValue: source))
    }
}

@Test func largePrimeSearchDistinguishesProofTimeoutAndProbable() async throws {
    let resolver = Resolver()
    for (source, expected) in [
        ("nextprime(2^64)", "18446744073709551629"),
        ("nextprime(2^64+isqrt(27))", "18446744073709551629"),
        ("nextprime(fib(100))", "354224848179261915131"),
        ("prevprime(2^64+100)", "18446744073709551709"),
        ("prevprime(2^64)", "18446744073709551557"),
        ("2+nextprime(2^64)", "18446744073709551631"),
        ("nthprime(1000000)", "15485863"),
        ("replace(nextprime(97),97,1009)", "1013"),
        ("replace(prevprime(2),2,97)", "89"),
        ("replace(isprime(2^127-1),123,321)", "1"),
        ("if(0,nextprime(2^4096),42)", "42"),
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.view?.copyText == expected && result.metadata.coverage == .complete, Comment(rawValue: source))
    }
    let probable = await resolver.evaluate(EvaluationInput("prevprime(2^521)"))
    #expect(probable.status.info?.code == "probable-prime" && probable.view == nil && probable.metadata.coverage == nil)

    let engine = Engine()
    for (source, expire) in [("nextprime(2^64)", true), ("nthprime(1000000)", false)] {
        let hold = FlintHold(1)
        defer { hold.release() }
        let work = Task { await engine.evaluate(source, hold: hold) }
        try #require(await hold.reached())
        #expect(await engine.evaluate("2+3").text == "5")
        if expire { hold.expire() } else { work.cancel() }
        let halted = await work.value
        if expire { #expect(halted.nativeStatus == QALC_STATUS_TIMEOUT) }
        #expect(halted.stopped && halted.text.isEmpty && halted.value == nil)
        hold.release()
        try #require(await hold.reached(finished: true))
    }
}

@Test func primeSearchBudgetCannotAssertComposite() async {
    let resolver = Resolver()
    let before = qalc_flint_started()
    for source in ["nthprime(1000001)", "nextprime(2^4096-1)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.info?.code == "prime-search-budget" && result.status.validity == .unsupported)
        #expect(result.view == nil && result.metadata.coverage == nil)
    }
    #expect(qalc_flint_started() == before)
    let composite = await resolver.evaluate(EvaluationInput("isprime(18446744073709551617)"))
    #expect(composite.view?.text == "false" && composite.metadata.coverage == .complete)
    let inexact = await resolver.evaluate(EvaluationInput("nextprime(pi)"))
    #expect(inexact.status.validity == .invalidInput && inexact.view == nil)
    let oversized = await resolver.evaluate(EvaluationInput("nextprime(fib(1000001)*0+7)"))
    #expect(oversized.status.info?.code == "size-limit" && oversized.view == nil)
}
