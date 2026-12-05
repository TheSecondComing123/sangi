import CQalc
import Testing
@testable import Sangi

@Test func symbolicMatricesOfferDecimalOnlyWhenDistinct() async {
    let resolver = Resolver()
    let inverse = await resolver.evaluate(EvaluationInput("inv([a,b;c,d])"))
    #expect(inverse.view?.text.contains("ad − bc") == true)
    #expect(!inverse.rowForms.contains(.decimal))
    let decimal = await resolver.evaluate(EvaluationInput("inv([a,b;c,d]) as decimal"))
    #expect(decimal.selected == .decimal && decimal.view?.text == inverse.view?.text)
    let mixed = await resolver.evaluate(EvaluationInput("[a/3,b;c,d]"))
    #expect(mixed.rowForms.contains(.decimal))
}

@Test func matrixShapeSurvivesCopyAndTranspose() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    for (source, rows, columns, copy) in [
        ("transpose([1,2])", 2, 1, "[[1], [2]]"),
        ("transpose([1;2])", 1, 2, "[[1, 2]]"),
        ("transpose([[i]])", 1, 1, "[[i]]"),
        ("transpose(matrix(1,2,[1,2]))", 2, 1, "[[1], [2]]")
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        let actual = try #require(result.view?.tree?.matrixRows)
        #expect(actual.count == rows && actual.allSatisfy { $0.count == columns }, Comment(rawValue: source))
        #expect(result.view?.copyText == copy)
        let replay = await resolver.evaluate(EvaluationInput(copy))
        #expect(replay.view?.tree?.matrixRows == actual)
    }

    let row = await resolver.evaluate(EvaluationInput("transpose([1/2;3/4])", request: FormRequest(.decimal)))
    let copy = try #require(row.view?.copyText)
    #expect(copy == "[[0.5, 0.75]]")
    let latex = try #require(row.view?.latex)
    guard case .input(let pasted) = Reading.matrixPaste(latex) else { Issue.record("Matrix paste failed"); return }
    #expect(pasted == "[[0.5, 0.75]]")
    let matrix = try #require(row.value)
    #expect(await engine.evaluate("A^T", bindings: ["A": matrix]).tree?.matrixRows?.count == 2)
}

@Test func exactMatrixOperationsSatisfyIdentities() async {
    let engine = Engine()
    let checks = [
        ("inv([1,2;3,4])*[1,2;3,4]", "[1  0; 0  1]"),
        ("[1,2;3,4]^-1", "[−2  1; (3 ∕ 2)  (−1 ∕ 2)]"),
        ("det(transpose([1,2;3,4]))", "−2"),
        ("det(transpose([[2]]))", "2"),
        ("det([a,b;c,d])", "ad − bc"),
        ("rank([1,2;2,4.000000000001])", "2"),
        ("rank(rref([1,2,3;2,4,6]))", "1"),
        ("rref(rref([3,1;0,0]))", "[1  (1 ∕ 3); 0  0]"),
        ("[1,1;1,0]^10", "[89  55; 55  34]"),
        ("cross([1,0,0],[0,1,0])", "[0  0  1]"),
        ("norm([3 m,4 m])", "5 m"),
        ("norm(-3)", "3"),
        ("magnitude(3+4i)", "5"),
        ("[[2]]^2", "[4]"),
        ("[[2]]^0", "[1]"),
        ("if(1, 7, inv([1,2;2,4]))", "7")
    ]
    for (source, expected) in checks {
        #expect(await engine.evaluate(source).text == expected, Comment(rawValue: source))
    }
    let ragged = await engine.evaluate(EvaluationInput("rank([[1,2],[3]])"))
    #expect(ragged.status.validity == .invalidInput)
    let singular = await engine.evaluate(EvaluationInput("inv([1,2;2,4])"))
    #expect(singular.status.validity == .undefined)
}

@Test func matrixInverseSupportsCompositeModulusWithoutUnitEntries() async {
    let resolver = Resolver()
    let composite = await resolver.evaluate(EvaluationInput("inv([2,3;3,2],6)"))
    #expect(composite.selected == .residues)
    #expect(composite.view?.copyText == "[[2, 3], [3, 2]]")
    let product = await resolver.evaluate(EvaluationInput("mod([2,3;3,2]*inv([2,3;3,2],6),6)"))
    #expect(product.view?.text == "[1  0; 0  1]")
    let none = await resolver.evaluate(EvaluationInput("inv([2,0;0,1],6)"))
    #expect(none.status.validity == .undefined && none.status.info?.message == "Matrix has no inverse mod 6")
    let zeroRing = await resolver.evaluate(EvaluationInput("inv([0,0;0,0],1)"))
    #expect(zeroRing.view?.copyText == "[[0, 0], [0, 0]]")
    for source in ["inv([1,0;0,1],0)", "inv([1,0;0,1],-5)", "inv([1/2,0;0,1],7)"] {
        #expect(await resolver.evaluate(EvaluationInput(source)).status.validity == .invalidInput, Comment(rawValue: source))
    }
}

@Test func inverseAndRREFChangeRetainedValue() async throws {
    let engine = Engine()
    let resolver = Resolver(engine: engine)
    let original = await resolver.evaluate(EvaluationInput("[3,1;0,2]"))
    let a = try #require(original.value)
    let decimal = await resolver.view(FormRequest(.decimal), of: original)
    #expect(decimal.value === a)
    #expect(await engine.evaluate("det(A)", bindings: ["A": a]).text == "6")

    let inverse = await engine.evaluate("inv(A)", bindings: ["A": a], captureValue: true)
    let inverted = try #require(inverse.value)
    #expect(await engine.evaluate("det(A)", bindings: ["A": inverted]).text == "1 ∕ 6")

    let reduced = await resolver.evaluate(EvaluationInput("rref([3,1;0,2])"))
    let reducedValue = try #require(reduced.value)
    #expect(reduced.rowForms == [.rref, .latex])
    #expect(await engine.evaluate("det(A)", bindings: ["A": reducedValue]).text == "1")

    let fractions = await resolver.evaluate(EvaluationInput("rref([3,1;0,0])"))
    let decimalRREF = await resolver.view(FormRequest(.decimal), of: fractions)
    #expect(fractions.rowForms == [.rref, .decimal, .latex])
    #expect(decimalRREF.value === fractions.value)
    #expect(decimalRREF.view?.copyText == "[[1, 0.(3)], [0, 0]]")
}

@Test @MainActor func nullspaceCarriesBasisOrientationAndAmbientDimension() async throws {
    let bar = BarModel()
    let clipboard = E2E.Clipboard()
    bar.e2eClipboard = clipboard
    bar.input = "nullspace([1,2;2,4])"
    await bar.waitForEvaluation()
    #expect(bar.tree?.matrixRows == [[.negate(.number("2")), .number("1")]])
    #expect(bar.note == "Basis vectors as rows")
    #expect(bar.copyAnswer())
    #expect(clipboard.text == "[[-2, 1]]")

    bar.input = "nullspace([1,0;0,1])"
    await bar.waitForEvaluation()
    #expect(bar.tree == .basis(.vector([]), ambientDimension: 2))
    #expect(bar.note == "Ambient dimension 2")
    #expect(bar.copyAnswer())
    #expect(clipboard.text == "nullspace(identity(2))")
    let copy = try #require(clipboard.text)
    let stored = try #require(ResultClipboard(text: copy, data: clipboard.data).payload)
    let replay = await Engine().replay(stored, form: .basis)
    #expect(replay?.tree == bar.tree)
    #expect(replay?.native?.matrixForm == "basis")
    let latex = try #require(replay?.tree?.latex)
    guard case .input(let expression)? = Reading.matrixPaste(latex) else { Issue.record("Zero subspace paste failed"); return }
    #expect(expression == "nullspace(identity(2))")
}

@Test func nullspaceBasisRowsAnnihilateInput() async throws {
    let engine = Engine()
    let basis = await engine.evaluate("kernel([1,2,3;2,4,6])", captureValue: true)
    #expect(basis.tree?.matrixRows?.count == 2)
    let value = try #require(basis.value)
    let product = await engine.evaluate("[1,2,3;2,4,6]*transpose(N)", bindings: ["N": value])
    #expect(product.text == "[0  0; 0  0]")
    let zero = await engine.evaluate("nullspace([0,0,0;0,0,0])")
    #expect(zero.tree?.matrixRows?.count == 3)
}

@Test func eigenvaluesPreserveMultiplicity() async {
    let resolver = Resolver()
    for (source, copy) in [
        ("eig([0,-1;1,0])", "[i, -i]"),
        ("eig([1,1;0,1])", "[1, 1]"),
        ("eig([1,1,0;0,1,0;1,0,1])", "[1, 1, 1]"),
        ("eig([0,-1/4;1,0])", "[i/2, -i/2]"),
        ("eig([0,0,0;1,0,-1;0,1,0])", "[i, -i, 0]"),
        ("eig([1,sqrt(2);0,1])", "[1, 1]")
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.metadata.retainedFidelity == .exact, Comment(rawValue: source))
        #expect(result.view?.copyText == copy, Comment(rawValue: source))
    }
}

@Test func vectorOperationsValidateShapeBeforeBroadcast() async {
    let resolver = Resolver()
    for source in [
        "dot([1,2],[1,2,3])", "dot(1,2)", "dot([[1]],[[2]])",
        "dot([1;2],[3,4])", "cross([1,2],[3,4])", "norm([[3,4]])", "norm([1 s,1 m])"
    ] {
        let invalid = await resolver.evaluate(EvaluationInput(source))
        #expect(invalid.status.validity == .invalidInput && invalid.view == nil, Comment(rawValue: source))
    }
    #expect(await resolver.evaluate(EvaluationInput("dot([1],[2])")).view?.text == "2")
    #expect(await resolver.evaluate(EvaluationInput("norm([3])")).view?.text == "3")
}

@Test func unsupportedGeneralEigenAvoidsProofLabel() async throws {
    let resolver = Resolver()
    let estimate = await resolver.evaluate(EvaluationInput("≈ eig([1,2;3,4])"))
    #expect(estimate.selected == .decimal)
    #expect(estimate.metadata.retainedFidelity == .estimate && estimate.view?.displayFidelity == .estimate)
    #expect(estimate.view?.copyText?.hasPrefix("≈ ") == true)
    #expect(estimate.metadata.coverage == nil)
    let nested = await resolver.evaluate(EvaluationInput("1*eig([1,2;3,4])"))
    #expect(nested.view?.displayFidelity == .estimate && nested.view?.copyText?.hasPrefix("≈ ") == true)
    let latex = await resolver.view(FormRequest(.latex), of: estimate)
    #expect(latex.view?.displayFidelity == .estimate)
    #expect(latex.view?.copyText?.hasPrefix(#"\approx "#) == true)
    let size = 17
    let cycle = (0..<size).map { row in
        (0..<size).map { column in column == (row + 1) % size ? "1" : "0" }.joined(separator: ",")
    }.joined(separator: ";")
    let unsupported = await resolver.evaluate(EvaluationInput("eig([\(cycle)])"))
    #expect(unsupported.status.validity == .unsupported && unsupported.metadata.coverage == .partial && unsupported.view == nil)
}

@Test func stoppedMatrixWorkReleasesCalculatorLane() async throws {
    let hold = FlintHold(1)
    let engine = Engine()
    let pending = Task { await engine.evaluate("abs(det(rref(identity(32))))", hold: hold) }
    defer { pending.cancel(); hold.release() }
    try #require(await hold.reached())
    #expect(await engine.evaluate("1/3+1/4").text == "7 ∕ 12")
    pending.cancel()
    #expect(await pending.value.stopped)
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(await engine.evaluate("det([1,2;3,4])").text == "−2")
}


@Test(arguments: [
    ("determinant of [a,b;c,d]", "ad − bc"),
    ("inverse of [[2]]", "[(1 ∕ 2)]"),
    ("row reduce [1,2;2,4]", "[1  2; 0  0]"),
    ("reduced row echelon form [1,2;2,4]", "[1  2; 0  0]"),
    ("rref([1,2;2,4]) as reduced row echelon form", "[1  2; 0  0]"),
    ("null space [1,2;2,4]", "[−2  1]"),
    ("kernel([1,2;2,4])", "[−2  1]"),
    ("rk([1,2;2,4])", "1"),
    ("eigvals([0,-1;1,0])", "[i  −i]"),
    ("dot product [1,2] and [3,4]", "11"),
    ("cross product of [1,0,0] and [0,1,0]", "[0  0  1]"),
    ("length [3,4]", "5"),
    ("[1,2;3,4]ᵀ", "[1  3; 2  4]")
])
func matrixSpellingsUseTheSameOperations(_ source: String, _ expected: String) async {
    #expect(await Resolver().evaluate(EvaluationInput(source)).view?.text == expected)
}
