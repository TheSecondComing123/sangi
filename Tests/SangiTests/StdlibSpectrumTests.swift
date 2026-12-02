import CQalc
import Testing
@testable import Sangi

private let cubicSpectrum = "eig([0,0,2;1,0,0;0,1,0])"

@Test func eigenvaluesRetainProofAndRepeatedRootMultiplicities() async throws {
    let resolver = Resolver()
    let repeated = await resolver.evaluate(EvaluationInput("eig([2,1,0;0,2,0;0,0,3])"))
    #expect(repeated.metadata.coverage == .complete && repeated.metadata.retainedFidelity == .exact)
    #expect(repeated.view?.copyText == "[2, 2, 3]")

    // Two copies of the same nontriangular cubic companion exercise
    // multiplicities from squarefree decomposition, including complex roots.
    let companion = ["0,0,2", "1,0,0", "0,1,0"]
    let rows = companion.map { $0 + ",0,0,0" } + companion.map { "0,0,0," + $0 }
    let source = "eig([\(rows.joined(separator: ";"))])"
    let result = await resolver.evaluate(EvaluationInput(source))
    guard case .vector(let roots)? = result.view?.tree else {
        Issue.record("Missing certified roots")
        return
    }
    #expect(roots.count == 6)
    #expect(Dictionary(grouping: roots, by: \.latex).values.map(\.count).sorted() == [2, 2, 2])
    #expect(result.metadata.coverage == .complete && result.metadata.retainedFidelity == .enclosure)
    #expect(result.view?.displayFidelity == .rounded && result.slot == "certified")

    let latex = await resolver.view(FormRequest(.latex), of: result)
    #expect(latex.metadata.coverage == .complete && latex.slot == "certified")
    #expect(latex.view?.copyText?.hasPrefix(#"\approx "#) == true)

    let snapshot = try #require(result.value?.snapshot)
    let text = try #require(result.view?.copyText)
    let clipboard = ResultClipboard(text: text, payload: .init(v: 1, value: snapshot,
        conditions: [], fidelity: .enclosure, interpretation: .init(expression: source, degrees: false, caretIsXOR: false),
        form: .decimal))
    let payload = try #require(ResultClipboard(text: clipboard.text, data: clipboard.data).payload)
    let replay = try #require(await Engine().replay(payload))
    #expect(replay.coverage == .complete && replay.retainedFidelity == .enclosure)
    #expect(replay.native?.certifiedSpectrum == true && replay.tree == result.view?.tree)
}

@Test func certifiedQuadraticDecimalKeepsSmallRoot() async {
    let resolver = Resolver()
    let exact = await resolver.evaluate(EvaluationInput("eig([1,2;3,4])"))
    #expect(exact.view?.copyText == "[(sqrt(33) + 5)/2, (5 - sqrt(33))/2]")
    let decimal = await resolver.view(FormRequest(.decimal), of: exact)
    #expect(decimal.metadata.retainedFidelity == .exact && decimal.metadata.coverage == .complete)
    #expect(decimal.view?.displayFidelity == .rounded && decimal.slot == "certified")

    let unbalanced = await resolver.evaluate(EvaluationInput("eig([2^180,1;1,0])", request: FormRequest(.decimal)))
    #expect(unbalanced.view?.copyText?.contains("−6.525304468E−55") == true)
    #expect(unbalanced.metadata.coverage == .complete && unbalanced.slot == "certified")
}

@Test func eigenvalueBudgetCannotPublishAnUnverifiedCompleteSet() async throws {
    let resolver = Resolver()
    let large = (0..<17).map { row in
        (0..<17).map { column in column == (row + 1) % 17 ? "1" : "0" }.joined(separator: ",")
    }.joined(separator: ";")
    let limited = await resolver.evaluate(EvaluationInput("eig([\(large)])"))
    #expect(limited.metadata.coverage == .partial && limited.view == nil && limited.slot == nil)

    let estimate = await resolver.evaluate(EvaluationInput("≈ eig([1,2;3,4])"))
    #expect(estimate.metadata.retainedFidelity == .estimate && estimate.metadata.coverage == nil && estimate.slot == nil)

    #if DEBUG
    let engine = Engine()
    for expire in [false, true] {
        let hold = FlintHold(1)
        defer { hold.release() }
        let work = Task { await engine.evaluate(cubicSpectrum, captureValue: true, canonical: true, hold: hold) }
        try #require(await hold.reached())
        #expect(await engine.evaluate("2+3").text == "5")
        if expire { hold.expire() } else { work.cancel() }
        let stopped = await work.value
        #expect(stopped.stopped && stopped.value == nil && stopped.coverage == nil)
        if expire { #expect(stopped.nativeStatus == QALC_STATUS_TIMEOUT) }
        hold.release()
        try #require(await hold.reached(finished: true))
    }
    #expect(await resolver.evaluate(EvaluationInput(cubicSpectrum)).metadata.coverage == .complete)
    #endif
}
