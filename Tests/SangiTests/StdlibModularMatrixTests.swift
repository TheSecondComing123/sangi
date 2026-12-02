import CQalc
import Testing
@testable import Sangi

@Suite(.serialized)
struct ModularMatrixTests {
    @Test func matrixPowerReducesEveryStepUnderCompositeModulus() async throws {
        let engine = Engine()
        // Independent Fibonacci recurrence, with its period found in the
        // small ring. The ordinary power at UInt64.max cannot fit in memory.
        let modulus = 6
        var cycle = [0]
        var current = 0, next = 1
        repeat {
            (current, next) = (next, (current + next) % modulus)
            cycle.append(current)
        } while current != 0 || next != 1
        cycle.removeLast()
        for exponent: UInt64 in [0, 1, 10, 1_000_000_000, .max] {
            let i = Int(exponent % UInt64(cycle.count))
            let a = cycle[(i + 1) % cycle.count], b = cycle[i], d = cycle[(i + cycle.count - 1) % cycle.count]

            let probe = FlintHold(0)
            let result = await engine.evaluate("[1,1;1,0]^\(exponent) mod 6", canonical: true, hold: probe)
            let multiplies = probe.matrixPowerMultiplications
            let bits = UInt64.bitWidth - exponent.leadingZeroBitCount
            #expect(multiplies == UInt64(max(0, bits - 1) + exponent.nonzeroBitCount))
            #expect(multiplies <= UInt64(2 * bits))
            #expect(result.tree?.exactCopy(.plain) == "[[\(a), \(b)], [\(b), \(d)]]")
            #expect(result.matrixForm == .residues && result.retainedFidelity == .exact)
        }
    }

    @Test func modularNegativeExponentNeedsInverse() async {
        let resolver = Resolver()
        for (source, expected) in [
            ("[2,3;3,2]^-1 mod 6", "[[2, 3], [3, 2]]"),
            ("[1,1;1,0]^(-2) mod 6", "[[1, 5], [5, 2]]"),
            ("[1,1;1,0]^(-1000000000) mod 6", "[[4, 3], [3, 1]]"),
            ("[[5]]^-3 mod 6", "[[5]]"),
            ("[0,0;0,0]^0 mod 6", "[[1, 0], [0, 1]]"),
        ] {
            let result = await resolver.evaluate(EvaluationInput(source))
            #expect(result.view?.copyText == expected && result.selected == .residues, Comment(rawValue: source))
        }
        for source in ["[2,0;0,1]^-1 mod 6", "[2,0;0,1]^-2 mod 6", "[1,1;1,1]^-1 mod 6"] {
            let result = await resolver.evaluate(EvaluationInput(source))
            #expect(result.status.validity == .undefined && result.view == nil)
            #expect(result.status.info?.message == "Matrix has no inverse mod 6")
        }
    }

    @Test func matrixPowerHonorsOperandCapsBeforeDispatch() async {
        let resolver = Resolver()
        for source in [
            "[1,1;1,0]^(2^64) mod 7", "[1,1;1,0]^(-(2^64)) mod 7",
            "[1,1;1,0]^2 mod 2^512", "identity(33)^2 mod 7",
            "[2^512,0;0,1]^2 mod 7", "[(2^512),0;0,1]^0 mod 7",
        ] {
            let result = await resolver.evaluate(EvaluationInput(source))
            #expect(result.status.info?.code == "size-limit" && result.view == nil, Comment(rawValue: source))
        }
        for source in [
            "[[1,2],[3]]^2 mod 5", "[1,2,3;4,5,6]^2 mod 5",
            "identity(0)^2 mod 7", "identity(-1)^2 mod 7",
            "[1/2,0;0,1]^2 mod 5", "[1 m,0;0,1]^2 mod 5",
            "[1,1;1,0]^(1/2) mod 7", "[1,1;1,0]^2 mod (7/2)",
            "[1,1;1,0]^2 mod 1", "[1,1;1,0]^2 mod 0", "[1,1;1,0]^2 mod -7",
        ] {
            let result = await resolver.evaluate(EvaluationInput(source))
            #expect(result.status.validity == .invalidInput && result.view == nil, Comment(rawValue: source))
        }
        let wide = await resolver.evaluate(EvaluationInput("[2^511,0;0,1]^2 mod 2^511"))
        #expect(wide.view?.copyText == "[[0, 0], [0, 1]]")
    }

    @Test func matrixPowerReadingAndExistingPowers() async throws {
        let resolver = Resolver()
        let source = "[1,1;1,0]^10 mod 7"
        for spelling in [source, "(\(source))", "[1,1;1,0]^10 modulo 7", "mod([1,1;1,0]^10,7)"] {
            let result = await resolver.evaluate(EvaluationInput(spelling))
            #expect(result.view?.copyText == "[[5, 6], [6, 6]]" && result.selected == .residues)
        }
        let base = await resolver.evaluate(EvaluationInput(source))
        let latex = await resolver.view(FormRequest(.latex), of: base)
        #expect(base.rowForms == [.residues, .latex] && latex.value === base.value)
        #expect(latex.view?.displayFidelity == .exact)
        for (spelling, expected) in [
            ("[1,1;1,0]^10", "[[89, 55], [55, 34]]"),
            ("inv([2,3;3,2],6)", "[[2, 3], [3, 2]]"),
            ("inv([1,0;0,1],1)", "[[0, 0], [0, 0]]"),
            ("3^10 mod 7", "4"), ("2^-1 mod 5", "1/2"), ("powmod(2,-1,5)", "3"),
            ("(inv(3))^2 mod 5", "1/9"), ("nCr(5,2) mod 6", "4"),
            ("if(0,[1,1;1,0],3)^10 mod 7", "4"),
            ("if(1=0,[1,1;1,0],3)^10 mod -7", "-3"),
            ("mod([1,2;3,4],2)", "[[1, 0], [1, 0]]"),
            ("[1,2;3,4]^2 mod 7 mod 2", "[[0, 1], [1, 1]]"),
            ("det(mod([1,1;1,0]^1000000000,6))", "-5"),
            ("sqrt(det(mod([1,1;1,0]^1000000000,6))+5)", "0"),
            ("mod(mod([1,1;1,0]^10,7)^1000000000,5)", "[[1, 0], [0, 1]]"),
            ("if(1,[1,1;1,0],0)^1000000000 mod 6", "[[1, 3], [3, 4]]"),
            ("if(1,mod([1,1;1,0]^1000000000,6),42)", "[[1, 3], [3, 4]]"),
            ("vertcat([1,1],[1,0])^1000000000 mod 6", "[[1, 3], [3, 4]]"),
            ("horzcat([1;1],[1;0])^1000000000 mod 6", "[[1, 3], [3, 4]]"),
            ("reshape([1,1,1,0],2,2)^1000000000 mod 6", "[[1, 3], [3, 4]]"),
            ("kron([1,1;1,0],identity(1))^1000000000 mod 6", "[[1, 3], [3, 4]]"),
            ("replace(mod(A^10,7),A,[1,1;1,0])", "[[5, 6], [6, 6]]"),
            ("replace([x,0;0,1],x,2)^1000000001 mod 7", "[[4, 0], [0, 1]]"),
            ("([1,1;1,0]+identity(2))^3 mod 6", "[[1, 2], [2, 5]]"),
            ("if(0,mod([1,1;1,0]^1000000000,6),42)", "42"),
        ] {
            let result = await resolver.evaluate(EvaluationInput(spelling))
            #expect(result.view?.copyText == expected, Comment(rawValue: spelling))
        }
        let undefined = await resolver.evaluate(EvaluationInput("if(1=0,[1,1;1,0],0)^0 mod 7"))
        #expect(undefined.status.validity == .undefined && undefined.view == nil)
        let engine = Engine()
        let binding = await engine.evaluate("[1,1;1,0]", captureValue: true, canonical: true)
        let matrix = try #require(binding.value)
        let bound = await engine.evaluate("A^1000000000 mod 6", bindings: ["A": matrix], canonical: true)
        #expect(bound.text == "[1  3; 3  4]" && bound.matrixForm == .residues)
    }

    @Test func matrixPowerReleasesCalculatorLaneAndStops() async throws {
        let engine = Engine()
        for expire in [false, true] {
            let hold = FlintHold(1)
            defer { hold.release() }
            let task = Task { await engine.evaluate("[1,1;1,0]^1000000000 mod 6", hold: hold) }
            try #require(await hold.reached())
            #expect(await engine.evaluate("2+3").text == "5")
            if expire { hold.expire() } else { task.cancel() }
            let halted = await task.value
            if expire { #expect(halted.nativeStatus == QALC_STATUS_TIMEOUT) }
            #expect(halted.stopped && halted.value == nil && halted.text.isEmpty)
            hold.release()
            try #require(await hold.reached(finished: true))
            #expect(hold.matrixPowerMultiplications == 0)
        }
    }
}
