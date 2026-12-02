import CQalc
import Synchronization
import Testing
@testable import Sangi

@Test func coefficientVectorRetainsInteriorZeros() async {
    let resolver = Resolver()
    let result = await resolver.evaluate(EvaluationInput("coefficients(3x^2-2, x)"))
    #expect(result.view?.tree == .coefficients([.number("3"), .number("0"), .negate(.number("2"))]))
    #expect(result.view?.copyText == "[3, 0, -2]")
    for (source, copy) in [
        ("coefficients(x^4-x^2)", "[1, 0, -1, 0, 0]"),
        ("coefficients(1/2*x^2+x/3)", "[1/2, 1/3, 0]"),
        ("coefficients(x-x)", "[0]"),
        ("coefficients(4, t)", "[4]"),
        ("coefficients(x^2*y+x^2*z+x*y+1, x)", "[y + z, y, 1]"),
        ("coefficients(x^2-y^2+z,x)", "[1, 0, -y^2 + z]"),
        ("coefficients(t*x^2-2,x)", "['t', 0, -2]"),
        ("coefficients(collect(x^2+y*x,x),x)", "[1, y, 0]"),
    ] {
        let coefficients = await resolver.evaluate(EvaluationInput(source))
        #expect(coefficients.view?.copyText == copy, Comment(rawValue: source))
        #expect(coefficients.metadata.retainedFidelity == .exact)
    }
}

@Test func collectedVertexAndHornerRecompose() async throws {
    let resolver = Resolver()
    let engine = Engine()
    let cases: [(String, FormID)] = [
        ("2x^2+8x+7", .vertex), ("-x^2+5x/3-1/7", .vertex), ("x^2-1", .vertex),
        ("2x^3-3x^2+4x-5", .horner), ("-x^9+3x^4/7-x^2", .horner),
        ("collect(-x^2*y+x^2*z+x*y-3*z/7, x)", .collected),
    ]
    for (source, form) in cases {
        let original = await resolver.evaluate(EvaluationInput(source))
        let value = try #require(original.value)
        let view = await resolver.view(FormRequest(form), of: original)
        #expect(view.value === value && view.view?.displayFidelity == .exact, Comment(rawValue: source))
        let copy = try #require(view.view?.copyText)
        for point in ["-3/2", "0", "1", "7/3"] {
            let fixed = "replace(replace(\(copy),y,2),z,-3)"
            let actual = await engine.evaluate("replace(\(fixed),x,\(point))")
            let expected = await engine.evaluate("replace(replace(replace(P,y,2),z,-3),x,\(point))", bindings: ["P": value])
            #expect(!actual.isError && !expected.isError && actual.text == expected.text, Comment(rawValue: copy))
        }
    }
    let sparse = await resolver.evaluate(EvaluationInput("3x^128-2x^5 as nested"))
    #expect(sparse.view?.copyText == "(3*x^123 - 2)*x^5")
    let dense = await resolver.evaluate(EvaluationInput("(x+1)^128 as horner form"))
    guard case .horner(_, let steps)? = dense.view?.tree else {
        Issue.record("The full Horner chain should use a flat display tree")
        return
    }
    #expect(steps.count == 127)
    #expect(dense.view?.copyText?.hasSuffix("*x + 128)*x + 1") == true)
    let spoken = await MainActor.run { dense.view?.tree?.spoken }
    #expect(spoken?.contains("times x, plus 1") == true)
}

@Test func collectUsesRequestedVariable() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let engine = Engine(observeNative: { operation in calls.withLock { $0.append(operation) } })
    let resolver = Resolver(engine: engine)
    let polynomial = "x^2*y+x^2*z+x*y+1"
    let grouped = await resolver.evaluate(EvaluationInput("collect(\(polynomial), x)"))
    #expect(grouped.selected == .collected)
    #expect(grouped.view?.copyText == "(y + z)*x^2 + y*x + 1")
    let value = try #require(grouped.value)
    let expanded = await resolver.view(FormRequest(.expanded), of: grouped)
    #expect(expanded.value === value && expanded.view?.copyText == "x^2*y + x^2*z + x*y + 1")
    #expect(calls.withLock { $0 } == [.evaluate, .format])
    for source in ["collect(\(polynomial), y)", "collect \(polynomial) by y",
                   "\(polynomial) as collected in y", "\(polynomial) as group by powers of y"] {
        let view = await resolver.evaluate(EvaluationInput(source))
        #expect(view.view?.copyText == "(x^2 + x)*y + x^2*z + 1", Comment(rawValue: source))
    }
    let ambiguous = await resolver.evaluate(EvaluationInput("collect(\(polynomial))"))
    #expect(ambiguous.view == nil && ambiguous.status.info?.message == "Choose a variable for collect")
    let binding = await engine.evaluate("7", captureValue: true)
    let bound = try #require(binding.value)
    let scoped = await engine.evaluate("collect(\(polynomial), y)", bindings: ["y": bound], canonical: true)
    #expect(scoped.tree?.exactCopy(.plain) == "(x^2 + x)*y + x^2*z + 1")
    #expect(await resolver.evaluate(EvaluationInput("collect (x+1)^2 by x")).selected == .collected)
    #expect(await resolver.evaluate(EvaluationInput("2+collect(x^2+y*x,x)")).view?.copyText == "x^2 + x*y + 2")
    #expect(await resolver.evaluate(EvaluationInput("coefficients(2 m+x^2,x)")).view == nil)
    #expect(await resolver.evaluate(EvaluationInput("coefficients(x^129,x)")).status.info?.code == "size-limit")
}

@Test func polynomialViewsPreserveOriginalConditions() async throws {
    let resolver = Resolver()
    let source = "(x^4-x)/(x-1)"
    let original = await resolver.evaluate(EvaluationInput(source))
    let expected = try #require(original.metadata.conditions.first)
    #expect(expected.text == "x ≠ 1" && expected.vanished)
    let shown = await resolver.view(FormRequest(.horner), of: original)
    #expect(shown.metadata.conditions == [expected])
    #expect(shown.view?.visibleConditions == [expected])
    #expect(shown.view?.copyText == "((x + 1)*x + 1)*x  (x ≠ 1)")
    let quadratic = await resolver.evaluate(EvaluationInput("(x^3-1)/(x-1) as completed square"))
    #expect(quadratic.view?.copyText == "(x + 1/2)^2 + 3/4  (x ≠ 1)")
    let coefficients = await resolver.evaluate(EvaluationInput("coefficients(\(source),x)"))
    #expect(coefficients.view?.copyText == "[1, 1, 1, 0]  (x ≠ 1)")
    let value = try #require(shown.value)
    let substitution = await Engine().evaluate("replace(P,x,1)", bindings: ["P": value], canonical: true)
    #expect(substitution.text.isEmpty && substitution.message == "Undefined")
}

@Test func stoppedHornerViewLeavesRetainedValueAvailable() async throws {
    let resolver = Resolver()
    let engine = Engine()
    let original = await resolver.evaluate(EvaluationInput("(x+1)^32"))
    let value = try #require(original.value)
    let hold = FlintHold(1)
    let work = Task {
        await engine.format(FormRequest(.horner), value: value, math: MathOptions(), hold: hold)
    }
    defer { work.cancel(); hold.release() }
    try #require(await hold.reached())
    #expect(await engine.evaluate("1/3+1/4").text == "7 ∕ 12")
    work.cancel()
    let stopped = await work.value
    #expect(stopped.stopped && stopped.text.isEmpty)
    hold.release()
    try #require(await hold.reached(finished: true))
    let repeatHold = FlintHold(1)
    let repeatWork = Task {
        await engine.format(FormRequest(.horner), value: value, math: MathOptions(), hold: repeatHold)
    }
    defer { repeatWork.cancel(); repeatHold.release() }
    try #require(await repeatHold.reached())
    repeatHold.expire()
    let timedOut = await repeatWork.value
    #expect(timedOut.nativeStatus == QALC_STATUS_TIMEOUT)
    let checkpoint = try #require(timedOut.checkpoint)
    repeatHold.release()
    try #require(await repeatHold.reached(finished: true))
    let jobs = qalc_flint_started()
    let resumed = await engine.format(FormRequest(.horner), value: value, math: MathOptions(), resuming: checkpoint)
    #expect(!resumed.isError && resumed.tree != nil)
    #expect(qalc_flint_started() == jobs)
    #expect(original.view?.copyText?.hasPrefix("x^32 + 32*x^31") == true)
}

@Test func interpolationRejectsConflictingDuplicateAbscissas() async {
    let resolver = Resolver()
    let conflict = await resolver.evaluate(EvaluationInput("interpolate([1/2,2;2/4,3], x)"))
    #expect(conflict.status.validity == .invalidInput)
    #expect(conflict.status.info?.message == "Two points share x = 1/2 with different y")
    #expect(conflict.view == nil)
    let consistent = await resolver.evaluate(EvaluationInput("interpolate([1/2,2;2/4,6/3;3/2,4])"))
    #expect(consistent.view?.copyText == "2*x + 1")
}

@Test func interpolationPassesThroughEveryPoint() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let points = [("3/2", "4/3"), ("-2", "5/7"), ("1/3", "-5/2"), ("0", "3/5")]
    let source = "interpolate([" + points.map { "\($0.0),\($0.1)" }.joined(separator: ";") + "], t)"
    let result = await resolver.evaluate(EvaluationInput(source))
    #expect(result.metadata.retainedFidelity == .exact && result.metadata.conditions.isEmpty)
    let retained = try #require(result.value)
    for (x, y) in points {
        let expected = await engine.evaluate(y)
        let actual = await engine.evaluate("replace(P,t,\(x))", bindings: ["P": retained])
        #expect(!actual.isError && actual.tree == expected.tree, Comment(rawValue: x))
    }
    let exported = await resolver.view(FormRequest(.latex), of: result)
    #expect(exported.value === retained && exported.view?.displayFidelity == .exact)
    let reducible = await resolver.evaluate(EvaluationInput("interpolate([0,-1;1,0;2,3], x)"))
    let factored = await resolver.view(FormRequest(.factored), of: reducible)
    #expect(factored.value === reducible.value && factored.view?.copyText == "(x - 1)*(x + 1)")
    let composed = await resolver.evaluate(EvaluationInput("coefficients(1 + interpolate([0,-1;1,0;2,3]), x)"))
    #expect(composed.view?.copyText == "[1, 0, 0]")
    let quotient = await resolver.evaluate(EvaluationInput("quotient(t^2-1+interpolate([[0,0]]),t-1)"))
    #expect(quotient.view?.copyText == "'t' + 1")
    let formal = await resolver.evaluate(EvaluationInput("interpolate([0,1;1,2;2,5],e)+e"))
    #expect(formal.view?.copyText == "'e'^2 + e + 1")
    let determinant = await engine.evaluate("det(identity(5))", captureValue: true)
    let ordinate = try #require(determinant.value)
    let bound = await engine.evaluate("interpolate([0,x;1,2], x)", bindings: ["x": ordinate], canonical: true)
    #expect(bound.tree?.exactCopy(.plain) == "x + 1")
}

@Test func interpolationValidatesCoordinatesAndPointLimit() async {
    let resolver = Resolver()
    for operand in ["[]", "[0,1]", "[1,2;3,4,5]", "[0,1;1,∞]", "[0,1;1,1/0]", "[0,1;1,0/0]",
                    "[0,1;1,pi]", "[0,1;1,sqrt(2)]", "[0,1;1,2+i]", "[0,1;1,2 m]", "[0,1;1,x/x]",
                    "[0,1;1,interval(1,2)]"] {
        let invalid = await resolver.evaluate(EvaluationInput("interpolate(\(operand), x)"))
        #expect(invalid.status.validity == .invalidInput && invalid.value == nil, Comment(rawValue: operand))
    }
    let single = await resolver.evaluate(EvaluationInput("interpolate([[2,sqrt(4)]], x)"))
    #expect(single.view?.copyText == "2")
    let zero = await resolver.evaluate(EvaluationInput("interpolate([1,0;2,0], x)"))
    #expect(zero.view?.copyText == "0")
    let unfinished = await resolver.evaluate(EvaluationInput("interpolate([0,1;1,2;2,5], t"))
    #expect(unfinished.view?.text == "t² + 1")
    let rows = (0..<32).map { "\($0),\($0 * $0 + 1)" }.joined(separator: ";")
    let limit = await resolver.evaluate(EvaluationInput("interpolate([\(rows)], x)"))
    #expect(limit.view?.copyText == "x^2 + 1")
    let overCount = await resolver.evaluate(EvaluationInput("interpolate([\(rows);0,1], x)"))
    #expect(overCount.status.info?.code == "size-limit")
    let overBits = await resolver.evaluate(EvaluationInput("interpolate([0,1;1,2^512], x)"))
    #expect(overBits.status.info?.code == "size-limit")
    let nestedWork = await resolver.evaluate(EvaluationInput("interpolate([0,det(identity(5));1,2], x)"))
    #expect(nestedWork.status.validity == .unsupported)
    #expect(nestedWork.status.info?.message == "Calculate the point data separately, then use it in interpolate")
}

@Test func interpolationWaitsOutsideCalculatorAndHonorsStopAndDeadline() async throws {
    let engine = Engine()
    let input = "interpolate([0,1;1,2;2,5], x)"
    for timeout in [false, true] {
        let hold = FlintHold(1)
        let work = Task { await engine.evaluate(input, captureValue: true, canonical: true, hold: hold) }
        defer { work.cancel(); hold.release() }
        try #require(await hold.reached())
        #expect(await engine.evaluate("1+2").text == "3")
        if timeout { hold.expire() } else { work.cancel() }
        let interrupted = await work.value
        #expect(interrupted.text.isEmpty && interrupted.value == nil)
        if timeout {
            #expect(interrupted.nativeStatus == QALC_STATUS_TIMEOUT && interrupted.checkpoint == nil)
        } else {
            #expect(interrupted.stopped)
        }
        hold.release()
        try #require(await hold.reached(finished: true))
    }
    #expect(await engine.evaluate(input).text == "x² + 1")
}
