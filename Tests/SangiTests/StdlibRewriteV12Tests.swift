import CQalc
import Synchronization
import Testing
@testable import Sangi

@Test func topLevelExpandUsesGuardedTrigOrLogRules() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let resolver = Resolver(engine: Engine(observeNative: { call in calls.withLock { $0.append(call) } }))
    let result = await resolver.evaluate(EvaluationInput("expand sin(2x)"))
    #expect(result.selected == .expanded)
    #expect(result.view?.text == "2 sin(x) cos(x)")
    #expect(result.view?.copyText == "2*sin(x)*cos(x)")
    #expect(result.rowForms == [.exact, .expanded, .latex])
    #expect(result.metadata.conditions.isEmpty)
    let retained = try #require(result.value)
    let original = await resolver.view(FormRequest(.exact), of: result)
    #expect(original.value === retained && original.view?.copyText == "sin(2*x)")
    #expect(calls.withLock { $0 } == [.evaluate, .format])

    for source in ["expand(sin(2x))", "sin(2x) as expanded", "x+sin(2x) as expanded trig"] {
        let view = await resolver.evaluate(EvaluationInput(source))
        #expect(view.view?.copyText?.hasSuffix("2*sin(x)*cos(x)") == true, Comment(rawValue: source))
    }
    let mixed = await resolver.evaluate(EvaluationInput("expand x+sin(2x)"))
    #expect(mixed.selected == .exact && mixed.view?.copyText == "x + sin(2*x)")
    #expect(mixed.status.info?.code == "form-not-applicable")
    #expect(await resolver.evaluate(EvaluationInput("2+expand(sin(2x))")).view?.copyText == "2 + sin(2*x)")
    #expect(await resolver.evaluate(EvaluationInput("expand (x+1)^2")).selected == .expanded)

    let genericLog = await resolver.evaluate(EvaluationInput("expand ln(2*pi)"))
    #expect(genericLog.selected == .expanded && genericLog.view?.copyText == "ln(pi) + ln(2)")
    for phrase in ["expand logs ln(2*pi)", "split logs ln(2*pi)", "ln(2*pi) as split logs"] {
        let expanded = await resolver.evaluate(EvaluationInput(phrase))
        #expect(expanded.selected == .expandedLogs && expanded.status.info == nil, Comment(rawValue: phrase))
        #expect(expanded.view?.copyText == "ln(pi) + ln(2)")
    }
    let sum = await resolver.evaluate(EvaluationInput("expand sin(x-y)"))
    #expect(sum.view?.copyText == "sin(x)*cos(y) - cos(x)*sin(y)")
    let numericAngle = await resolver.evaluate(EvaluationInput("expand sin(2*pi)"))
    #expect(numericAngle.view?.copyText == "2*sin(pi)*cos(pi)")
    let draft = await resolver.evaluate(EvaluationInput("sin(2x)"))
    #expect(Completion.atEnd(of: "sin(2x) as expanded t")?.formMatches(for: draft).map(\.id) == [.expandedTrig])
}

@Test func logCondenseKeepsDomainAndRejectsUnprovedSign() async throws {
    let resolver = Resolver()
    let engine = Engine()
    for source in ["condense(ln(2)+ln(3))", "condense ln(2)+ln(3)", "combine logs ln(2)+ln(3)"] {
        let combined = await resolver.evaluate(EvaluationInput(source))
        #expect(combined.selected == .condensed)
        #expect(combined.view?.text == "ln(6)" && combined.view?.copyText == "ln(6)")
        #expect(combined.metadata.retainedFidelity == .exact && combined.metadata.conditions.isEmpty)
    }
    for (source, expected) in [
        ("ln(x)+ln(y) as one log", "Condensed needs x > 0 and y > 0"),
        ("ln(x)+ln(3) as one log", "Condensed needs x > 0"),
        ("ln(x*y) as expanded logs", "Expanded logs needs x > 0 and y > 0"),
        ("log(2,x)+log(3,x) as one log", "Condensed needs x > 0 and x ≠ 1"),
    ] {
        let refused = await resolver.evaluate(EvaluationInput(source))
        #expect(refused.status.info?.message == expected, Comment(rawValue: source))
        #expect(refused.status.info?.code == "form-not-applicable")
        #expect(refused.view != nil && refused.metadata.conditions.isEmpty)
    }
    for source in ["ln(2*pi)+1/(2-2)", "ln(2*pi)+0/0", "ln(2*pi)+log(2,1)"] {
        let result = await resolver.evaluate(EvaluationInput(source + " as expanded logs"))
        #expect(result.status.validity == .undefined && result.view == nil, Comment(rawValue: source))
    }
    let sign = await resolver.evaluate(EvaluationInput("ln((-2)*(-3)) as expanded logs"))
    #expect(sign.status.info?.code == "form-not-applicable" && sign.metadata.conditions.isEmpty)
    let mixedBase = await resolver.evaluate(EvaluationInput("log(2,3)+log(4,5) as one log"))
    #expect(mixedBase.status.info?.code == "form-not-applicable")
    let knownBase = await resolver.evaluate(EvaluationInput("log(2,3)+log(4,3) as one log"))
    #expect(knownBase.view?.copyText == "log(8, 3)")
    let mixedTrig = await resolver.evaluate(EvaluationInput("ln(2*pi)+sin(2x) as expanded logs"))
    #expect(mixedTrig.view?.copyText == "ln(pi) + ln(2) + sin(2*x)")
    let aliasedBase = await resolver.evaluate(EvaluationInput("condense(log2(2)+log2(3))"))
    let snapshot = try #require(aliasedBase.value?.snapshot)
    let payload = ResultClipboard.Payload(v: 1, value: snapshot, conditions: [], fidelity: .exact,
                                          interpretation: .init(expression: "log(6, 2)", degrees: false, caretIsXOR: false),
                                          form: .condensed)
    #expect(await engine.replay(payload, form: .condensed)?.text == "log(6, 2)")

    let branch = await resolver.evaluate(EvaluationInput("ln(exp(4i))"))
    #expect(branch.view?.copyText == "(4 - 2*pi)*i")
    let nested = await resolver.evaluate(EvaluationInput("1+condense(ln(exp(4i)))"))
    #expect(nested.view?.copyText == "1 + (4 - 2*pi)*i")
}

@Test func powerReductionRespectsAngleConvention() async throws {
    let resolver = Resolver()
    let engine = Engine()
    for degrees in [false, true] {
        var math = MathOptions()
        math.degrees = degrees
        let expansion = await resolver.evaluate(EvaluationInput("expand sin(2x)", math: math))
        #expect(expansion.selected == .expanded && expansion.view?.displayFidelity == .exact)
        #expect(expansion.view?.copyText == (degrees ? "2*sin(x*deg)*cos(x*deg)" : "2*sin(x)*cos(x)"))
        let result = await resolver.evaluate(EvaluationInput("cos(x)^4-sin(x)^4 as power-reduced", math: math))
        #expect(result.selected == .powerReduced && result.view?.text == "cos(2x)")
        #expect(result.view?.copyText == (degrees ? "cos(2*x*deg)" : "cos(2*x)"))
        let retained = try #require(result.value)
        for point in degrees ? ["0", "30", "45"] : ["0", "pi/6", "pi/4"] {
            let base = await engine.evaluate("replace(ans,x,\(point))", bindings: ["ans": retained], canonical: true, math: math)
            let copy = try #require(result.view?.copyText)
            let replayed = await engine.evaluate("replace(\(copy),x,\(point))", canonical: true)
            #expect(replayed.text == base.text, Comment(rawValue: point))
        }
    }
    let explicit = await resolver.evaluate(EvaluationInput("cos(x*rad)^4-sin(x*rad)^4 as reduce powers"))
    #expect(explicit.view?.copyText == "cos(2*x*rad)")
    for connector in ["as", "as a", "in", "to"] {
        let result = await resolver.evaluate(EvaluationInput("sin(x)*cos(y) \(connector) product to sum"))
        #expect(result.selected == .powerReduced)
        #expect(result.view?.copyText == "(sin(x + y) + sin(x - y))/2")
    }
    let offer = await resolver.evaluate(EvaluationInput("sin(x)*cos(y)"))
    for partial in ["power-r", "product to su"] {
        #expect(Completion.atEnd(of: "sin(x)*cos(y) as \(partial)")?.formMatches(for: offer).map(\.id) == [.powerReduced])
    }
    let poles = await resolver.evaluate(EvaluationInput("cos(1/(x-1))^2+sin(1/(x-1))^2 as power reduction"))
    #expect(poles.view?.copyText == "1  (x − 1 ≠ 0)")
    #expect(poles.view?.visibleConditions.count == 1)
    #expect(poles.slot == "x − 1 ≠ 0")
    let poleValue = try #require(poles.value)
    let undefined = await engine.evaluate("replace(ans,x,1)", bindings: ["ans": poleValue], canonical: true)
    #expect(undefined.nativeStatus == QALC_STATUS_UNDEFINED)
}

@Test func guardedRewriteCapsAndCancellationLeaveExactAvailable() async {
    let resolver = Resolver()
    let source = (1...48).map { "sin(7*(x+\($0)))" }.joined(separator: "+")
    let oversized = await resolver.evaluate(EvaluationInput(source + " as expanded trig"))
    #expect(oversized.status.info?.code == "form-not-applicable" && oversized.selected == .exact)
    let exact = await resolver.evaluate(EvaluationInput("sin(2x)"))
    let work = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await resolver.view(FormRequest(.expandedTrig), of: exact)
    }
    let stopped = await work.value
    #expect(stopped.status.request == .cancelled)
    #expect(exact.view?.copyText == "sin(2*x)")
    #expect(await resolver.view(FormRequest(.expandedTrig), of: exact).view?.copyText == "2*sin(x)*cos(x)")
}
