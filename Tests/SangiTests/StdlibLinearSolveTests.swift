import Synchronization
import Testing
@testable import Sangi

private let familySource = "linsolve([1,2;2,4],[3,6])"
private let solutionForms: [FormID] = [.solutions, .augmentedRREF, .latex]

@Test func exactAffineSystemHasOrderedVariables() async throws {
    let resolver = Resolver()
    for (input, names, text) in [
        ("2x+y=5, x-y=1", ["x", "y"], "x = 2, y = 1"),
        ("y+x=3, 2*x=4", ["y", "x"], "y = 1, x = 2"),
        ("solve([2x+y=5,x-y=1],[y,x])", ["y", "x"], "y = 1, x = 2"),
        ("solve([2x+y=5,x-y=1])", ["x", "y"], "x = 2, y = 1"),
        ("solve([2m+n=5,m-n=1],[m,n])", ["m", "n"], "m = 2, n = 1"),
        ("solve([x=1],[x])", ["x"], "x = 1")
    ] {
        let result = await resolver.evaluate(EvaluationInput(input))
        guard case .affineSolution(let order, [], false, _, []) = result.view?.tree else {
            Issue.record("No unique affine result for \(input)")
            continue
        }
        #expect(order == names)
        #expect(result.view?.text == text)
        #expect(result.view?.copyText == text)
        #expect(result.selected == .solutions && result.rowForms == solutionForms)
    }

    let scoped = Engine()
    let bound = try #require(await scoped.evaluate("2", captureValue: true).value)
    let explicit = await scoped.evaluate("solve([x+y=3,x-y=1],[y,x])", bindings: ["x": bound])
    #expect(explicit.text == "y = 1, x = 2")
    let inferred = await scoped.evaluate("x*y+z=5, y-z=1", bindings: ["x": bound])
    #expect(inferred.text == "y = 2, z = 1")
}

@Test func linearSolveSeparatesUniqueFamilyAndEmpty() async throws {
    let resolver = Resolver()
    let unique = await resolver.evaluate(EvaluationInput("linsolve([1,0;0,1],[5;7])"))
    #expect(unique.view?.copyText == "[5, 7]")
    #expect(unique.metadata.coverage == .complete)

    let family = await resolver.evaluate(EvaluationInput(familySource))
    #expect(family.view?.text == "[3, 0] + t[−2, 1]")
    #expect(family.view?.copyText == "[3, 0] + t[-2, 1]  (t ∈ ℝ)")
    #expect(family.metadata.coverage == .complete)
    #expect(family.value != nil)

    let empty = await resolver.evaluate(EvaluationInput("linsolve([1,2;2,4],[3,7])"))
    #expect(empty.status.validity == .valid && empty.metadata.coverage == .provedEmpty)
    #expect(empty.status.info?.message == "No solutions (inconsistent system)")
    #expect(empty.status.info?.action == nil && empty.view == nil && empty.value == nil)

    let namedEmpty = await resolver.evaluate(EvaluationInput("x=1, x=2"))
    #expect(namedEmpty.metadata.coverage == .provedEmpty)

    let all = await resolver.evaluate(EvaluationInput("linsolve([0,0;0,0],[0,0])"))
    #expect(all.view?.text == "[0, 0] + t1[1, 0] + t2[0, 1]")
    let complex = await resolver.evaluate(EvaluationInput("solve([t+x=1],[t,x]) over C"))
    #expect(complex.view?.copyText == "(t, x) = [1, 0] + t1[-1, 1]  (t1 ∈ ℂ)")
}

@Test @MainActor func augmentedRREFKeepsLeftAndRightColumnLabels() async throws {
    let calls = Mutex<[Engine.NativeOperation]>([])
    let engine = Engine(observeNative: { operation in calls.withLock { $0.append(operation) } })
    let resolver = Resolver(engine: engine)
    let original = await resolver.evaluate(EvaluationInput("solve([2x+y=5,x-y=1],[y,x])"))
    let augmented = await resolver.view(FormRequest(.augmentedRREF), of: original)
    guard case .augmentedRREF(let names, let rows) = augmented.view?.tree else {
        Issue.record("Missing labelled augmented matrix")
        return
    }
    #expect(names == ["y", "x"])
    #expect(rows == [[.number("1"), .number("0"), .number("1")], [.number("0"), .number("1"), .number("2")]])
    #expect(augmented.value != nil && augmented.value === original.value)
    #expect(augmented.view?.copyText == "[y, x | b] = [1, 0 | 1; 0, 1 | 2]")
    #expect(augmented.view?.tree?.spoken.contains("coefficient columns y, x, right-hand side b") == true)
    #expect((await resolver.view(FormRequest(.latex), of: augmented)).view?.copyText == "y = 1, x = 2")
    #expect(calls.withLock { $0 } == [.evaluate, .format])

    let bar = BarModel()
    let clipboard = E2E.Clipboard()
    bar.e2eClipboard = clipboard
    bar.input = familySource
    await bar.waitForEvaluation()
    #expect(bar.copyAnswer())
    let copied = try #require(clipboard.text)
    let payload = try #require(ResultClipboard(text: copied, data: clipboard.data).payload)
    let replay = try #require(await engine.replay(payload, form: .augmentedRREF))
    #expect(replay.text == "[1  2 | 3; 0  0 | 0]")
    #expect(replay.tree?.exactCopy(.plain) == "[A | b] = [1, 2 | 3; 0, 0 | 0]")
    let retained = try #require(replay.value)
    let previous = await engine.evaluate("ans", bindings: ["ans": retained], canonical: true)
    #expect(previous.text == "[3, 0] + t[−2, 1]")
    #expect(previous.native?.coverage == .complete)
}

@Test func linearSolveRejectsUnprovedAndInvalidSystems() async {
    let resolver = Resolver()
    for input in ["x^2+y=1, x-y=0", "x*y=1, x-y=0", "xy=1, x-y=0", "x/x+y=2, y=1",
                  "linsolve([x^0],[1])", "linsolve([sqrt(2)],[1])", "linsolve([[1*m]],[1])",
                  "solve([x+y=1,x-y=0],[x])"] {
        let result = await resolver.evaluate(EvaluationInput(input))
        #expect(result.status.validity == .unsupported && result.view == nil && result.metadata.coverage == nil,
                Comment(rawValue: input))
    }
    for input in ["linsolve([[1,2],[3]],[4,5])", "linsolve([1,0;0,1],[1])",
                  "linsolve([1,0;0,1],[[1,2]])", "solve([x+y=1],[x,x])"] {
        let result = await resolver.evaluate(EvaluationInput(input))
        #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: input))
    }
    let undefined = await resolver.evaluate(EvaluationInput("linsolve([1/0],[1])"))
    #expect(undefined.status.validity == .undefined && undefined.view == nil)
    let lazy = await resolver.evaluate(EvaluationInput("linsolve([if(1,1,1/0)],[1])"))
    #expect(lazy.view?.text == "[1]")
    let oversized = await resolver.evaluate(EvaluationInput("linsolve([1],[2^512])"))
    #expect(oversized.status.info?.code == "size-limit")
    #expect(Reading("x=1, y=").unfinished)
}

@Test func stoppedLinearSolveLeavesCalculatorAvailable() async throws {
    let engine = Engine()
    let hold = FlintHold(1)
    let pending = Task { await engine.evaluate(familySource, captureValue: true, hold: hold) }
    defer { pending.cancel(); hold.release() }
    try #require(await hold.reached())
    #expect(await engine.evaluate("1/3+1/4").text == "7 ∕ 12")
    pending.cancel()
    let stopped = await pending.value
    #expect(stopped.stopped && stopped.text.isEmpty && stopped.value == nil)
    hold.release()
    try #require(await hold.reached(finished: true))
    #expect(await engine.evaluate(familySource).text == "[3, 0] + t[−2, 1]")
}

@Test func seededRationalSystemsSatisfyAffineIdentities() async throws {
    let resolver = Resolver()
    var seed: UInt64 = 7026
    func random(_ limit: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int((seed >> 32) % UInt64(limit))
    }
    func rational() -> SmallFraction { SmallFraction(random(9) - 4, random(5) + 1) }

    for index in 0..<64 {
        let m = random(5) + 1, n = random(5) + 1
        var a = (0..<m).map { _ in (0..<n).map { _ in rational() } }
        if index % 4 == 0 { a[m - 1] = a[0] }
        if index % 4 == 1 { for row in a.indices { a[row][n - 1] = .zero } }
        let b = product(a, (0..<n).map { _ in rational() })
        let matrix = "[" + a.map { "[" + $0.map(\.text).joined(separator: ",") + "]" }.joined(separator: ",") + "]"
        let rhs = "[" + b.map(\.text).joined(separator: ",") + "]"
        let input = "linsolve(\(matrix),\(rhs))"
        let result = await resolver.evaluate(EvaluationInput(input))
        guard case .affineSolution([], let parameters, false, let particular, let directions) = result.view?.tree else {
            Issue.record("Missing solution for seed 7026, case \(index): \(input)")
            continue
        }
        let point = try particular.map { try #require(SmallFraction($0)) }
        let basis = try directions.map { try $0.map { try #require(SmallFraction($0)) } }
        #expect(product(a, point) == b, Comment(rawValue: input))
        #expect(basis.allSatisfy { product(a, $0).allSatisfy { $0 == .zero } }, Comment(rawValue: input))
        #expect(parameters.count == n - rank(a), Comment(rawValue: input))
        #expect(rank(basis) == basis.count, Comment(rawValue: input))
    }
}

private func product(_ matrix: [[SmallFraction]], _ vector: [SmallFraction]) -> [SmallFraction] {
    matrix.map { zip($0, vector).reduce(.zero) { $0 + $1.0 * $1.1 } }
}

private func rank(_ matrix: [[SmallFraction]]) -> Int {
    guard let width = matrix.first?.count else { return 0 }
    var rows = matrix
    var pivot = 0
    for column in 0..<width {
        guard let next = (pivot..<rows.count).first(where: { rows[$0][column] != .zero }) else { continue }
        rows.swapAt(pivot, next)
        for row in (pivot + 1)..<rows.count {
            let ratio = rows[row][column] / rows[pivot][column]
            for cell in column..<width { rows[row][cell] = rows[row][cell] - ratio * rows[pivot][cell] }
        }
        pivot += 1
    }
    return pivot
}

private struct SmallFraction: Equatable {
    let numerator: Int
    let denominator: Int

    static let zero = Self(0, 1)
    var text: String { "\(numerator)/\(denominator)" }

    init(_ numerator: Int, _ denominator: Int) {
        precondition(denominator != 0)
        var a = abs(numerator), b = abs(denominator)
        while b != 0 { (a, b) = (b, a % b) }
        self.numerator = numerator / a * (denominator < 0 ? -1 : 1)
        self.denominator = abs(denominator) / a
    }

    init?(_ node: MathNode) {
        let parts = node.exactCopy(.plain)?.split(separator: "/") ?? []
        guard (1...2).contains(parts.count), let n = Int(parts[0]),
              let d = parts.count == 1 ? 1 : Int(parts[1]), d != 0 else { return nil }
        self.init(n, d)
    }

    static func + (a: Self, b: Self) -> Self {
        Self(a.numerator * b.denominator + b.numerator * a.denominator, a.denominator * b.denominator)
    }
    static func - (a: Self, b: Self) -> Self {
        a + Self(-b.numerator, b.denominator)
    }
    static func * (a: Self, b: Self) -> Self {
        Self(a.numerator * b.numerator, a.denominator * b.denominator)
    }
    static func / (a: Self, b: Self) -> Self {
        Self(a.numerator * b.denominator, a.denominator * b.numerator)
    }
}
