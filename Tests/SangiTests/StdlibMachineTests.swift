import CQalc
import Dispatch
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

@Test func signedWidthCopyRoundTripsNegativeValues() async throws {
    let resolver = Resolver()
    let cases = [
        ("-42 as signed 8-bit binary", "11010110", 8, "−42"),
        ("-42 as int16", "1111111111010110", 16, "−42"),
        ("-128 as int8", "10000000", 8, "−128"),
        ("127 as int8", "01111111", 8, "127"),
        ("0 as int32", String(repeating: "0", count: 32), 32, "0"),
        ("-9223372036854775808 as int64", "1" + String(repeating: "0", count: 63), 64, "−9223372036854775808"),
        ("-1 as signed 1-bit binary", "1", 1, "−1"),
    ]
    for (source, bits, width, exact) in cases {
        let result = await resolver.evaluate(EvaluationInput(source, copyStyle: .unicode))
        let copy = try #require(result.view?.copyText, Comment(rawValue: source))
        #expect(result.status.successful && result.selected == .binaryWidth, Comment(rawValue: source))
        #expect(result.slot == "signed" && result.view?.text == bits + "₂")
        #expect(result.view?.displayFidelity == .exact && result.metadata.retainedFidelity == .exact)
        #expect(copy == "fromtwos(0b\(bits), \(width))" && result.copyText(style: .plain) == copy)
        for caretIsXOR in [false, true] {
            var math = MathOptions()
            math.caretIsXOR = caretIsXOR
            let decoded = await resolver.evaluate(EvaluationInput(copy, math: math))
            #expect(decoded.status.successful && decoded.view?.text == exact, Comment(rawValue: copy))
        }
        let decimal = await resolver.view(FormRequest(.exact), of: result)
        #expect(decimal.value === result.value && decimal.view?.text == exact && decimal.slot == nil)
        let word = await resolver.view(FormRequest(.binaryWidth), of: decimal)
        #expect(word.value === result.value && word.view?.copyText == copy)
    }
}

@Test func unsignedWidthRejectsNegativeValueAndOverflow() async {
    let resolver = Resolver()
    let passing = [
        ("214 as 8-bit binary", "11010110", "214"),
        ("255 as unsigned 8-bit binary", "11111111", "255"),
        ("5 as uint16", "0000000000000101", "5"),
        ("18446744073709551615 as uint64", String(repeating: "1", count: 64), "18446744073709551615"),
    ]
    for (source, bits, exact) in passing {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.successful && result.slot == "unsigned" && result.view?.text == bits + "₂")
        #expect(result.view?.copyText == "0b" + bits)
        let decoded = await resolver.evaluate(EvaluationInput("0b" + bits))
        #expect(decoded.view?.text == exact)
    }
    let invalid = [
        "-1 as uint8", "256 as uint8", "18446744073709551616 as uint64",
        "128 as int8", "-129 as int8", "9223372036854775808 as int64",
        "1/2 as int8", "1 kg as int8", "[1,2] as int8", "1 == 1 as int8",
        "sin(1) as int8", "4 +/- 0.01 as int8", "1 as 0-bit binary", "1 as 65-bit binary",
        "1 as 999999999999999999999-bit binary", "fromtwos(256, 8)", "fromtwos(-1, 8)",
        "fromtwos(1/2, 8)", "fromtwos(1, 0)", "fromtwos(1, 65)", "fromtwos(1, 1/2)",
    ]
    for source in invalid {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
    }
    let nested = await resolver.evaluate(EvaluationInput("2 * fromtwos(128, 4+4) + fromtwos(127, 8)"))
    #expect(nested.status.successful && nested.view?.text == "−129")
}

@Test func fractionalRadixReportsTermination() async throws {
    let resolver = Resolver()
    let cases = [
        ("5/15 as base 3", "0.1₃", #"base("0.1", 3)"#, "1 ∕ 3"),
        ("1/16 as base 4", "0.01₄", #"base("0.01", 4)"#, "1 ∕ 16"),
        ("-19/12 as duodecimal", "−1.7₁₂", #"base("-1.7", 12)"#, "−19 ∕ 12"),
        ("1/8 as base 12", "0.16₁₂", #"base("0.16", 12)"#, "1 ∕ 8"),
        ("37/36 as base 36", "1.1₃₆", #"base("1.1", 36)"#, "37 ∕ 36"),
        ("71/36 as base 36", "1.Z₃₆", #"base("1.Z", 36)"#, "71 ∕ 36"),
    ]
    for (source, display, copy, exact) in cases {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.selected == .base && result.status.successful && result.view?.text == display, Comment(rawValue: source))
        #expect(result.view?.copyText == copy && result.view?.displayFidelity == .exact)
        let decoded = await resolver.evaluate(EvaluationInput(copy, request: FormRequest(.exact)))
        #expect(decoded.view?.text == exact, Comment(rawValue: copy))
        let fraction = await resolver.view(FormRequest(.fraction), of: result)
        #expect(fraction.namedForms.contains(.base) && fraction.value === result.value)
        let radix = await resolver.view(FormRequest(.base), of: fraction)
        #expect(radix.view?.copyText == copy && radix.value === result.value)
    }
    for (source, base, copy) in [("1/6 as base 3", 3, "1/6"), ("1/5 as base 12", 12, "1/5")] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .valid && result.selected == .fraction)
        #expect(result.status.info?.message == "No terminating base-\(base) representation")
        #expect(result.view?.copyText == copy && !result.namedForms.contains(.base))
    }
    let capped = await resolver.evaluate(EvaluationInput("1/3^20000 as base 3"))
    #expect(capped.status.info?.message == "Radix fraction is too large to display")
    #expect(capped.selected == .fraction && capped.view?.displayFidelity == .exact)
}

@Test func fixedWidthFormattingCanBeCancelledBeforePublication() async throws {
    let (entered, crossing) = AsyncStream.makeStream(of: Void.self)
    let resume = DispatchSemaphore(value: 0)
    let resolver = Resolver(engine: Engine(observeNative: { operation in
        guard operation == .format else { return }
        crossing.yield()
        resume.wait()
    }))
    let exact = await resolver.evaluate(EvaluationInput("-42"))
    let word = try #require(MachineWord("int8"))
    let task = Task { await resolver.view(FormRequest(.binaryWidth, parameter: .machineWord(word)), of: exact) }
    var worker = entered.makeAsyncIterator()
    _ = await worker.next()
    task.cancel()
    resume.signal()
    let cancelled = await task.value
    #expect(cancelled.status.request == .cancelled)
    #expect(cancelled.selected == .exact && cancelled.view?.text == "−42" && cancelled.value === exact.value)
}

@Test func fixedWidthViewPreservesBindingsAndRestrictions() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    var scope = SessionScope()
    let one = await engine.evaluate("1", captureValue: true)
    scope.definitions = try #require(await scope.updating("a", source: "1", answer: one, using: engine, math: .init()))
    let source = "a+2 as int8"
    let dependent = await engine.evaluate(source, bindings: scope.bindings, captureValue: true, previewAssignment: true)
    scope.definitions = try #require(await scope.updating("b", source: source, answer: dependent, using: engine, math: .init()))
    let two = await engine.evaluate("2", captureValue: true)
    scope.definitions = try #require(await scope.updating("a", source: "2", answer: two, using: engine, math: .init()))
    let updated = await engine.evaluate("b+1", bindings: scope.bindings)
    #expect(updated.text == "5")

    let word = await resolver.evaluate(EvaluationInput("x/x as int8"))
    let copy = "fromtwos(0b00000001, 8)  (x ≠ 0)"
    #expect(word.view?.copyText == copy && word.slot == "x ≠ 0  ·  signed")
    let latex = await resolver.view(FormRequest(.latex), of: word)
    #expect(latex.rowForms.contains(.binaryWidth) || latex.namedForms.contains(.binaryWidth))
    let restored = await resolver.view(FormRequest(.binaryWidth), of: latex)
    #expect(restored.value === word.value && restored.view?.copyText == copy)
}

@Test func fixedWidthCompletionPreservesWidthAndSignedness() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for (input, insertion, prefix) in [
        ("-42 as signed 8-bit bin", "signed 8-bit binary", "11010110₂"),
        ("-42 as int6", "signed 64-bit binary", "11111111"),
        ("42 as uint1", "unsigned 16-bit binary", "0000000000101010₂"),
        ("42 as 13-bit bin", "13-bit binary", "0000000101010₂"),
    ] {
        let query = try #require(Completion.atEnd(of: input))
        #expect(query.partialForm)
        guard case .target(let source, _) = query else { Issue.record("Expected a form target"); continue }
        let value = await resolver.evaluate(EvaluationInput(source))
        let matches = await query.targets(of: value, using: engine)
        #expect(matches.rows.map(\.insertion) == [insertion])
        #expect(matches.rows.first?.preview?.text.hasPrefix(prefix) == true)
    }
}
