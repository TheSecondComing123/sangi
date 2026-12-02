import Synchronization
import Testing
@testable import Sangi

@Test func characteristicCoefficientsAreDescendingWithZeros() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let engine = Engine(observeNative: { operation in calls.withLock { $0.append(operation) } })
    let resolver = Resolver(engine: engine)
    let original = await resolver.evaluate(EvaluationInput("charpoly([0,-1;1,0])"))
    let value = try #require(original.value)
    #expect(original.selected == .expanded)
    #expect(original.rowForms == [.expanded, .coefficients, .latex])
    let coefficients = await resolver.view(FormRequest(.coefficients), of: original)
    #expect(coefficients.value === value)
    #expect(coefficients.metadata.kind == .polynomial && coefficients.view?.displayFidelity == .exact)
    #expect(coefficients.view?.tree == .coefficients([.number("1"), .number("0"), .number("1")]))
    #expect(coefficients.view?.copyText == "[1, 0, 1]")
    let latex = await resolver.view(FormRequest(.latex), of: coefficients)
    #expect(latex.view?.copyText == #"\lambda^{2} + 1"#)
    #expect(calls.withLock { $0 } == [.evaluate, .format])

    let fraction = await resolver.evaluate(EvaluationInput("charpoly([1/2,0;0,1/3]) as coefficients"))
    #expect(fraction.view?.copyText == "[1, -5/6, 1/6]")
    let trailingZero = await resolver.evaluate(EvaluationInput("charpoly([1,0;0,0]) as coefficients"))
    #expect(trailingZero.view?.copyText == "[1, -1, 0]")
}

@Test func characteristicPolynomialMatchesDetLambdaIMinusA() async throws {
    let engine = Engine()
    var seed: UInt64 = 26
    func next(_ limit: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int((seed >> 32) % UInt64(limit))
    }
    let points = ["-3/2", "-1", "-1/3", "0", "2/3", "5/4"]
    for size in 2...5 {
        for _ in 0..<8 {
            let entries = (0..<size).map { _ in (0..<size).map { _ in "\(next(19) - 9)/\(next(7) + 1)" } }
            let source = entries.map { $0.joined(separator: ",") }.joined(separator: ";")
            let polynomial = await engine.evaluate("charpoly([\(source)], x)", captureValue: true, canonical: true)
            let value = try #require(polynomial.value)
            for point in points.prefix(size + 1) {
                let matrix = entries.enumerated().map { row, cells in
                    cells.enumerated().map { column, cell in
                        row == column ? "(\(point))-(\(cell))" : "-(\(cell))"
                    }.joined(separator: ",")
                }.joined(separator: ";")
                let determinant = await engine.evaluate("det([\(matrix)])")
                let substituted = await engine.evaluate("replace(P,x,(\(point)))", bindings: ["P": value])
                #expect(!determinant.isError && !substituted.isError && !determinant.approximate && !substituted.approximate)
                #expect(substituted.text == determinant.text, "A=[\(source)], λ=\(point)")
            }
        }
    }
}

@Test func conjugateTransposePreservesShapeAndInvolutes() async throws {
    let engine = Engine()
    for (source, rows, columns, copy) in [
        ("[[2+i]]", 1, 1, "[[2 - i]]"),
        ("[[1+2i,3,-4i]]", 3, 1, "[[1 - 2*i], [3], [4*i]]"),
        ("[1+i;2;3i]", 1, 3, "[[1 - i, 2, -3*i]]"),
        ("[1+2i,2,3;4,5-i,6]", 3, 2, "[[1 - 2*i, 4], [2, 5 + i], [3, 6]]")
    ] {
        let result = await engine.evaluate("conjtranspose(\(source))", captureValue: true, canonical: true)
        let matrix = try #require(result.tree?.matrixRows)
        #expect(matrix.count == rows && matrix.allSatisfy { $0.count == columns }, Comment(rawValue: source))
        #expect(result.tree?.exactCopy(.plain) == copy, Comment(rawValue: source))
        let value = try #require(result.value)
        let involution = await engine.evaluate("conjtranspose(A)", bindings: ["A": value])
        let original = await engine.evaluate(source)
        #expect(involution.tree?.matrixRows == original.tree?.matrixRows, Comment(rawValue: source))
    }
    for expression in ["sin(1)", "cos(1)+i*sin(1)"] {
        let original = await engine.evaluate("[[\(expression)]]")
        let result = await engine.evaluate("conjtranspose(conjtranspose([[\(expression)]]))")
        #expect(result.tree?.matrixRows == original.tree?.matrixRows)
        #expect(result.tree?.matrixRows?.count == 1 && result.approximate)
    }
    let radical = await engine.evaluate("conjtranspose([[sqrt(2)+i*sqrt(3)]])")
    #expect(radical.tree?.exactCopy(.plain) == "[[sqrt(2) - i*sqrt(3)]]" && !radical.approximate)
}

@Test func characteristicVariableStaysLocalAndComposes() async throws {
    let engine = Engine()
    let scope = await engine.evaluate("7", captureValue: true)
    let bound = try #require(scope.value)
    let characteristic = await engine.evaluate("charpoly([[λ]],λ)", bindings: ["λ": bound],
                                              captureValue: true, canonical: true)
    #expect(characteristic.text == "λ − 7")
    let polynomial = try #require(characteristic.value)
    let reused = await engine.evaluate("P", bindings: ["P": polynomial], captureValue: true, canonical: true)
    #expect(reused.isCharacteristicPolynomial && reused.text == "λ − 7")
    let shown = await engine.format(FormRequest(.coefficients), value: try #require(reused.value), math: MathOptions())
    #expect(shown.text == "[1, −7]")

    let derivative = await engine.evaluate("diff(charpoly([1,2;3,4],x),x)")
    #expect(derivative.text == "2x − 5")
    let replaced = await engine.evaluate("replace(charpoly([[2]]), 'λ', 7)")
    #expect(replaced.text == "5")
    let solved = await engine.evaluate("solve(charpoly(identity(2),x)=0,x)")
    #expect(solved.text == "x = 1")
    let nested = await engine.evaluate("charpoly([[2]])+1")
    let source = try #require(nested.tree?.exactCopy(.plain))
    #expect(source == "'λ' - 1")
    #expect(!(await engine.evaluate(source)).isError)
    #expect(await engine.evaluate("if(1,7,charpoly([1,2]))").text == "7")
}

@Test func matrixInvariantsValidateShapeAndEntryLimits() async {
    let resolver = Resolver()
    for (source, message) in [
        ("charpoly([1,2])", "Expected a square matrix"),
        ("charpoly([[1,2],[3]])", "Expected a rectangular matrix"),
        ("charpoly([[1]],t+1)", "Characteristic polynomial needs a variable name"),
        ("trace(3)", "Expected a rectangular matrix"),
        ("trace([1,2;3,4;5,6])", "Expected a square matrix"),
        ("trace([1,date(2020,1,1);0,2])", "Matrix entries must be finite scalars"),
        ("trace([1,1 m+1 s;0,2])", "Can't add quantities with different units")
    ] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.validity == .invalidInput && result.status.info?.message == message, Comment(rawValue: source))
    }
    let complex = await resolver.evaluate(EvaluationInput("charpoly([[i]])"))
    #expect(complex.status.validity == .unsupported && complex.view == nil)
    for source in ["charpoly(identity(33))", "charpoly([[2^512]])"] {
        let result = await resolver.evaluate(EvaluationInput(source))
        #expect(result.status.info?.code == "size-limit" && result.value == nil, Comment(rawValue: source))
    }
    let rows = (0..<32).map { row in
        (0..<32).map { column in row == column ? "1/(2^500+\(1 + 2 * (row % 3)))" : "0" }.joined(separator: ",")
    }.joined(separator: ";")
    let denominatorLimit = await resolver.evaluate(EvaluationInput("charpoly([\(rows)])"))
    #expect(denominatorLimit.status.info?.message == "Matrix coefficients grow beyond the calculation limit")
    #expect(await resolver.evaluate(EvaluationInput("trace([1 m,0;0,50 cm])")).view?.text == "1.5 m")
    #expect(await resolver.evaluate(EvaluationInput("trace([[1+i]])")).view?.copyText == "1 + i")
    #expect(await resolver.evaluate(EvaluationInput("trace(conjtranspose([1+i,2;3,i]))")).view?.copyText == "1 - 2*i")
}

@Test func matrixInvariantSpellingsAndLegacyExports() async {
    let engine = Engine()
    for (source, expected) in [
        ("characteristic polynomial of [1,2;3,4]", "λ² − 5λ − 2"),
        ("matrix trace of [1,2;3,4]", "5"),
        ("trace of [1,2;3,4]", "5"),
        ("conjugate transpose of [1+i;2]", "[(1 − i)  2]"),
        ("[1+i;2]ᴴ", "[(1 − i)  2]"),
        ("1 tr to deg", "360°"),
        ("adj([1,2;3,4])", "[4  −2; −3  1]")
    ] {
        #expect(await engine.evaluateLegacyCLI(source).text == expected, Comment(rawValue: source))
    }
    #expect(await engine.evaluateLegacyCLI("charpoly([1,2;3,4]) as coefficients").text == "[1, −5, −2]")
    #expect(await engine.evaluateLegacyCLI("charpoly([1,2;3,4]) as latex").text == #"\lambda^{2} - 5\lambda - 2"#)
}

@Test func stoppedCharacteristicWorkLeavesCalculatorAvailable() async throws {
    let engine = Engine()
    let hold = FlintHold(1)
    let task = Task { await engine.evaluate("charpoly(identity(32))", captureValue: true, canonical: true, hold: hold) }
    defer { task.cancel(); hold.release() }
    try #require(await hold.reached())
    #expect(await engine.evaluate("1/3+1/4").text == "7 ∕ 12")
    task.cancel()
    let cancelled = await task.value
    #expect(cancelled.stopped && cancelled.text.isEmpty && cancelled.value == nil)
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(await engine.evaluate("charpoly(identity(2))").text == "λ² − 2λ + 1")
}
