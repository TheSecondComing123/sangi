import Foundation
import Synchronization
import Testing
@testable import Sangi

@Test func solvedRootsSatisfyOriginalEquationAndDomain() async throws {
    let resolver = Resolver()
    for (source, original) in [
        ("solve((x^2-1)/(x-1)=0,x)", "(x^2-1)/(x-1)"),
        ("solve(x^2=4,x)", "x^2-4"),
        ("solve(x^(1/2)=2,x)", "x^(1/2)-2"),
    ] {
        let answer = await resolver.evaluate(EvaluationInput(source))
        let copy = try #require(answer.view?.copyText)
        let list = copy.split(separator: "(", maxSplits: 1)[0].dropFirst("x = ".count)
        for root in list.split(separator: ",") {
            let verification = await resolver.evaluate(EvaluationInput("replace(\(original),x,\(root))==0"))
            #expect(verification.view?.text == "true", Comment(rawValue: "\(source): \(root)"))
        }
        #expect(answer.metadata.retainedFidelity == .exact)
    }

    for source in ["solve(x*gamma(x)=0,x)", "solve(x*atan2(x,x)=0,x)", "solve(x^2=-(y^2+1),x)",
                   "solve(x^2=interval(1,4),x)", "solve(x=1±1,x)"] {
        let answer = await resolver.evaluate(EvaluationInput(source))
        #expect(answer.view == nil, Comment(rawValue: source))
    }
    let zeta = await resolver.evaluate(EvaluationInput("solve((x+1)*zeta(x+2)=0,x)"))
    guard case .solutions(_, _, let roots, _) = zeta.view?.tree else {
        Issue.record("Expected the trivial zeta zeros")
        return
    }
    #expect(!roots.isEmpty && roots.allSatisfy {
        ($0.exactCopy(.plain, caretIsXOR: false).flatMap(Double.init) ?? .infinity) <= -4
    })
    let zeroPower = await resolver.evaluate(EvaluationInput("solve(x^0=1,x)"))
    #expect(zeroPower.view?.text == "x ∈ ℝ ∖ {0}")
}

@Test func symmetricPairRendersCompactlyAndCopiesBothRoots() async throws {
    let resolver = Resolver()
    let answer = await resolver.evaluate(EvaluationInput("solve(x^2=4,x)"))
    #expect(answer.view?.text == "x = ±2")
    #expect(answer.view?.copyText == "x = -2, 2")
    #expect(answer.copyText(style: .unicode) == "x = −2, 2")
    guard case .solutions(_, false, let roots, .some(.plusMinus)) = answer.view?.tree else {
        Issue.record("Expected two exact roots and a compact rendering")
        return
    }
    #expect(roots.count == 2)
    let latex = await resolver.view(FormRequest(.latex), of: answer)
    #expect(latex.view?.copyText == "x = -2, 2")
    let repeated = await resolver.evaluate(EvaluationInput("solve((x-2)^2=0,x)"))
    #expect(repeated.view?.text == "x = 2")
}

@Test func complexRetryIsNewOperation() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let engine = Engine(observeNative: { operation in calls.withLock { $0.append(operation) } })
    for source in ["solve(x^2+x+1=0,x)", "isolate x in x^2+x+1=0",
                   "solve x^2+x+1=0 for x in terms of y", "what is solve(x^2+x+1=0,x)?",
                   "solve(x^2+x+1=0,x) over R as exact", "roots(x^2+x+1)"] {
        calls.withLock { $0.removeAll() }
        let real = await engine.evaluate(source)
        #expect(real.text.isEmpty && real.native?.coverage == .provedEmpty)
        let fix = try #require(real.diagnostic?.fix, Comment(rawValue: source))
        #expect(fix.label == "Show complex solutions")
        let range = try #require(Range(fix.range, in: source))
        let retry = source.replacingCharacters(in: range, with: fix.replacement)
        let complex = await engine.evaluate(retry)
        #expect(complex.text == "x = (−1 ± i√3) ∕ 2", Comment(rawValue: retry))
        #expect(calls.withLock { $0 } == [.evaluate, .evaluate])
    }
}

@Test @MainActor func conditionalSolveCarriesAllBranches() async throws {
    let resolver = Resolver()
    let source = "solve y=m*x+b for x"
    let answer = await resolver.evaluate(EvaluationInput(source))
    guard case .conditional(let branches) = answer.metadata.coverage else {
        Issue.record("Expected conditional coverage")
        return
    }
    #expect(branches.map(\.text) == ["x = (y − b) ∕ m", "all x ∈ ℝ if m = 0 and y = b",
                                    "no solutions if m = 0 and y ≠ b"])
    #expect(answer.slot == "m ≠ 0")
    let latex = await resolver.view(FormRequest(.latex), of: answer)
    #expect(latex.view?.copyText?.contains(#"m = 0\text{ and }y \ne b"#) == true)

    let model = BarModel()
    model.input = source
    await model.waitForEvaluation()
    for form in [AnswerForm.exact, .latex] {
        model.select(form)
        await model.waitForEvaluation()
        #expect(model.spokenAnswer.contains("all real values of x if m equals 0 and y equals b"))
        #expect(model.spokenAnswer.contains("no solutions if m equals 0 and y does not equal b"))
    }
}

@Test func affineSolveKeepsParameterDenominators() async {
    let resolver = Resolver()
    let guarded = await resolver.evaluate(EvaluationInput("solve x/(a*b)=1 for x"))
    #expect(guarded.view?.copyText == "x = a*b  (a ≠ 0, b ≠ 0)")
    #expect(guarded.metadata.coverage == .complete)
    let factored = await resolver.evaluate(EvaluationInput("solve m*x+m=0 for x"))
    #expect(factored.view?.copyText == "x = -1  (m ≠ 0)\nall x ∈ ℝ if m = 0")
    let nonlinear = await resolver.evaluate(EvaluationInput("solve x^2/a=1 for x"))
    #expect(nonlinear.view == nil && nonlinear.status.validity == .unsupported)
    let wide = await resolver.evaluate(EvaluationInput(
        "solve x/(a_1+a_2+a_3+a_4)+x/(b_1+b_2+b_3+b_4)+x/(c_1+c_2+c_3+c_4)=1 for x"))
    #expect(wide.view == nil && wide.status.validity == .unsupported)
}

@Test func allEmptyAndSearchedSolutionsAreDistinct() async {
    let resolver = Resolver()
    let all = await resolver.evaluate(EvaluationInput("solve(x/x=1,x)"))
    #expect(all.metadata.coverage == .provedAll)
    #expect(all.view?.text == "x ∈ ℝ ∖ {0}")
    let empty = await resolver.evaluate(EvaluationInput("solve((x^2-1)/(x-1)=2,x)"))
    #expect(empty.metadata.coverage == .provedEmpty && empty.view == nil)
    let searched = await resolver.evaluate(EvaluationInput("solve(cos(x)=x,x)"))
    #expect(searched.metadata.coverage == .searched("-20", "20"))
    #expect(searched.view?.displayFidelity == .estimate)
    #expect(searched.view?.copyText?.contains("searched −20…20") == true)
}

@Test func roundedViewKeepsDistinctRootIdentities() async throws {
    let resolver = Resolver()
    let answer = await resolver.evaluate(EvaluationInput("solve((x-1)^2=10^-80,x)"))
    guard case .solutions(_, false, let exact, nil) = answer.view?.tree else {
        Issue.record("Expected two distinct exact roots")
        return
    }
    #expect(exact.count == 2 && exact[0] != exact[1])
    let decimal = await resolver.view(FormRequest(.decimal), of: answer)
    guard case .solutions(_, true, let shown, nil) = decimal.view?.tree else {
        Issue.record("Expected two rounded roots")
        return
    }
    #expect(shown.count == 2 && shown[0] == shown[1])
    #expect(decimal.view?.text == "x ≈ 1.0000000000, 1.0000000000")
    #expect(decimal.view?.copyText == decimal.view?.text)
    let restored = await resolver.view(FormRequest(.exact), of: decimal)
    #expect(restored.view?.tree == answer.view?.tree)
}

@Test func provedEmptyNeverUsesSearchMissState() async {
    let resolver = Resolver()
    for source in ["solve x=x+1", "solve(x^2+x+1=0,x)", "solve(x^2=4,x)  (x ≠ 2, x ≠ -2)"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.coverage == .provedEmpty)
        #expect(result.status.info?.code == "proved-empty")
        #expect(result.status.info?.message == "No real solutions")
    }
    let missed = await resolver.evaluate(EvaluationInput("solve(cos(x)=x-100,x)"))
    #expect(missed.metadata.coverage == .searched("-20", "20"))
    #expect(missed.status.info?.message == "No root found in −20…20")
    #expect(missed.status.info?.action == nil && missed.view == nil)
}

@Test func sampledZerosCannotProveIdentity() async {
    // Every 1/8-grid point satisfies this equation, while x = 1/32 does not.
    let resolver = Resolver()
    let result = await resolver.evaluate(EvaluationInput("solve(sin(8*pi*x)+cos(8*pi*x)=1,x)"))
    #expect(result.metadata.coverage == .searched("-20", "20"))
    let counterexample = await resolver.evaluate(EvaluationInput("sin(pi/2)+cos(pi/2)==1"))
    #expect(counterexample.view?.text == "true") // A second point on the circle is still a root.
    let outsideGrid = await resolver.evaluate(EvaluationInput("sin(pi/4)+cos(pi/4)==1"))
    #expect(outsideGrid.view?.text == "false")
}

@Test(arguments: ["rearrange x+y=3 for y", "isolate y in x+y=3", "isolate y from x+y=3",
                  "make y the subject of x+y=3", "y in terms of x in x+y=3", "solve x+y=3 for y in terms of x"])
func rearrangementSpellingsShareTheEquationReader(_ source: String) async {
    let answer = await Resolver().evaluate(EvaluationInput(source))
    #expect(answer.intent == .solve(target: "y", domain: .real))
    #expect(answer.view?.text == "y = 3 − x")
}

@Test func periodicProofKeepsIntegerParameterDistinct() async {
    let resolver = Resolver()
    let radians = await resolver.evaluate(EvaluationInput("solve cos(x)=1/2"))
    #expect(radians.metadata.coverage == .complete)
    #expect(radians.view?.text == "x = 2πn + π ∕ 3, 2πn − π ∕ 3")
    #expect(radians.view?.copyText?.hasSuffix("(n ∈ ℤ)") == true)
    let degrees = await resolver.evaluate(EvaluationInput("solve(sin(x*deg)=1,x)"))
    #expect(degrees.view?.text == "x = 360n + 90" && degrees.metadata.coverage == .complete)
    let collision = await resolver.evaluate(EvaluationInput("solve(sin(n)=0,n)"))
    #expect(collision.view?.text == "n = πk" && collision.slot == "k ∈ ℤ")
    #expect(collision.status.info == nil)
}

@Test func cancellingAWaitingEquationDoesNotPublishRoots() async throws {
    let hold = FlintHold(1)
    defer { hold.release() }
    let engine = Engine()
    let solve = Task { await engine.evaluate("solve(x^2=4,x)", canonical: true, hold: hold) }
    try #require(await hold.reached())
    solve.cancel()
    let ordinary = await engine.evaluate("2+3")
    #expect(ordinary.text == "5")
    let cancelled = await solve.value
    #expect(cancelled.stopped && cancelled.text.isEmpty && cancelled.value == nil)
    hold.release()
    try #require(await hold.reached(finished: true))
}
