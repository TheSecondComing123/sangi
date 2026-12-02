import Foundation
import Testing
@testable import Sangi

@Suite(.serialized)
struct MathTests {
    @Test(arguments: [
        ("2 + 3 − 1 × 8 / 4", "3"), ("2^3^2", "512"), ("20!", "2432902008176640000"),
        ("7!!", "105"), ("7%3", "1"), ("div(-7,3)", "−2"), ("floor(-1.2)", "−2"),
        ("ceil(-1.2)", "−1"), ("round(2.7)", "3"), ("abs(-5)", "5"), ("gamma(5)", "24"), ("erf(0)", "0"),
        ("sin(π/6)", "1 ∕ 2"), ("cos(60°)", "1 ∕ 2"), ("tan(π/4)", "1"), ("asin(1/2)", "π ∕ 6"),
        ("acos(1/2)", "π ∕ 3"), ("atan(1)", "π ∕ 4"), ("atan2(1,-1)", "(3 ∕ 4) ⋅ π"),
        ("atan2(-1,-1)", "(−3 ∕ 4) ⋅ π"), ("atan2(1,0)", "π ∕ 2"),
        ("sinh(0)+cosh(0)+tanh(0)", "1"), ("i^2", "−1"), ("(1+i)^10", "32i"),
        ("re(3+4i)", "3"), ("im(3+4i)", "4"), ("arg(i)", "π ∕ 2"), ("conj(3+4i)", "3 − 4i"),
        ("ln e", "1"), ("log 100", "2"), ("log2 8", "3"), ("log10 10000", "4"), ("log_2 8", "3"), ("exp(0)", "1"),
        ("expand (x+1)^5", "x⁵ + 5x⁴ + 10x³ + 10x² + 5x + 1"),
        ("simplify sin²x + cos²x", "1"), ("solve 2x+1=5", "x = 2"), ("x^4-5x^2+4=0", "x = −2, −1, 1, 2"),
        ("∂/∂y x²y", "x²"), ("d/dx x^3 at x = 2", "12"),
        ("∫ 0..1 x²", "1 ∕ 3"), ("∫ 0..∞ exp(-x)", "1"),
        ("det [1 2; 3 4]", "−2"), ("inv([1 2; 3 4])", "[−2  1; (3 ∕ 2)  (−1 ∕ 2)]"),
        ("inv([1 2; 3 4],5)", "[3  1; 4  2]"),
        ("rref([1 2; 2 4])", "[1  2; 0  0]"), ("rank([1 2; 2 4])", "1"), ("null([1 2; 2 4])", "[−2  1]"),
        ("isprime(1e18+9)", "true"), ("isprime(341550071728321)", "false"),
        ("isprime(18446744073709551557)", "true"), ("isprime(18446744073709551615)", "false"),
        ("factor(360)", "2³ ⋅ 3² ⋅ 5"), ("σ(12)", "28"), ("d(12)", "6"),
        ("gcd(24,18)", "6"), ("lcm(24,18)", "72"), ("egcd(30,12)", "[6  1  −2]"), ("inv(3,1e9+7)", "333333336"),
        ("pow(2,1e18,998244353)", "242199768"), ("2^10^18 mod 998244353", "242199768"),
        ("φ(36)", "12"), ("phi(36)", "12"), ("x≡2 (3), x≡3 (5)", "[8  15]"),
        ("x≡2 (6), x≡8 (9)", "[8  18]"), ("fib(1e18) mod 1e9+7", "209783453"),
        ("fib(50) mod 10^9 + 7", "586268941"), ("-7 mod 3", "2"), ("2+3 mod 4", "1"),
        ("nCr(5,2)", "10"), ("nPr(5,2)", "20"), ("catalan(4)", "14"),
        ("nCr(1e6,5e5) mod 1e9+7", "996692777"), ("nCr(1000000008, 1000000007) mod 1e9+7", "1"),
        ("mean(1,2,6)", "3"), ("median(1,3,8)", "3"), ("stdev(1,2,3)", "1"), ("pstdev(1,3)", "1"), ("normcdf(0,0,1)", "1 ∕ 2"),
        ("0b1011 + 0xff", "266"), ("255 in oct", "0o377"), ("255 in base 36", "73₃₆"),
        ("5&3", "1"), ("5|3", "7"), ("~5", "−6"), ("5 xor 3", "6"), ("5 ⊕ 3", "6"),
        ("1 << 40", "1099511627776"), ("7 >> 1", "3"), ("popcount(255)", "8"), ("clz(12,8)", "4"), ("ctz(12)", "2"),
        ("5 cm", "5 cm"), ("5 ft in cm", "152.4 cm"), ("5 kg to g", "5000 g"), ("2 h to s", "7200 s"),
        ("20 °C to K", "293.15 K"), ("20 Δ°C to K", "20 Δ°C"), ("20 Δ°C to Δ°F", "36 Δ°F"),
        ("30 °C - 10 °F", "(380 ∕ 9) Δ°C"),
        ("5 km/h to m/s", "(25 ∕ 18) m ∕ s"), ("9.8 m/s² * 3 s", "29.4 m ∕ s"),
        ("limit(sin(x)/x,x,0)", "1"), ("2.5!", "(15 ∕ 8) ⋅ √(π)"),
        ("x!", "factorial(x)"), ("1/infinity", "0"), ("infinity - 1", "+∞")
    ])
    func mathFeatureExamples(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        #expect(!answer.isError && answer.text == expected, "\(input) → \(answer.text), \(answer.message ?? "")")
    }

    @Test(arguments: [
        ("0^0", "Undefined"), ("∞−∞", "Undefined"), ("0·∞", "Undefined"), ("1^∞", "Undefined"), ("∞/∞", "Undefined"),
        ("factorial(-1)", "Factorial is undefined here"), ("gamma(0)", "Gamma is undefined here"),
        ("7 mod 0", "Can't take mod 0"), ("7 % 0", "Can't take mod 0"),
        ("tan 90°", "tan is undefined at this angle"), ("zeta(1)", "zeta is undefined at 1"),
        ("limit(1/x,x,0)", "Limit does not exist"), ("solve x=x+1", "No real solutions"),
        ("solve x=x", "x ∈ ℝ"), ("f(x)=x^2", "Can't define functions yet"),
        ("20 °C + 10 °F", "Can’t add absolute temperatures. Subtract them, or add a temperature difference"),
        ("20 °C + 10 K", "Can’t add absolute temperatures. Subtract them, or add a temperature difference"),
        ("2 * 20 °C", "Can’t multiply temperatures"), ("20 °C / 10 °C", "Can’t multiply temperatures"),
        ("20 °C * 20 °C", "Can’t multiply temperatures"), ("5 kg to m/s", "Can't convert to incompatible units")
    ])
    func mathDomainStatus(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        let status = answer.message.flatMap { Status.from($0, isError: answer.isError, input: input) }
        if answer.native?.coverage == .provedAll {
            #expect(answer.text == expected && !answer.isError)
        } else {
            #expect(status.map { String($0.text.characters) } == expected, "\(input) → \(answer.text), \(answer.message ?? "")")
            #expect(answer.text.isEmpty || answer.isError)
        }
    }

    @Test func modularAndScientificForms() async {
        let engine = Engine()
        let composite = await engine.evaluate("nCr(1e6, 5e5) mod 1e9+8")
        #expect(composite.text == "959178528" && composite.message == "Composite modulus")
        #expect(await engine.evaluate("255 in hex", form: .hex).text == "0xFF")
        #expect(await engine.evaluate("11 in bin", form: .binary).text == "0b1011")
        #expect(await engine.evaluate("2^200", form: .scientific).text == "1.607E60")
    }

    @Test func equationAndCalculusResults() async throws {
        let engine = Engine()
        let bound = try #require((await engine.evaluate("5", captureValue: true)).value)
        #expect(await engine.evaluate("solve x^2=4", bindings: ["x": bound]).text == "x = ±2")
        let noRealRoots = await engine.evaluate("x^2=-4")
        #expect(!noRealRoots.isError && noRealRoots.text.isEmpty)
        #expect(noRealRoots.diagnostic?.fix?.label == "Show complex solutions")
        let complex = await engine.evaluate("x^2=-4 over ℂ")
        #expect(complex.text == "x = ±2i" && complex.tree?.latex.contains("\\begin{bmatrix}") == false)
        let cubic = await engine.evaluate("x^3 - 2x - 5 = 0")
        #expect(!cubic.isError && cubic.text == "x ≈ 2.0945515")
        let numeric = await engine.evaluate("cos x = x")
        #expect(numeric.approximate && numeric.text == "x ≈ 0.7390851332" && numeric.note == "1 candidate in −20…20")
        let derivative = await engine.evaluate("d/dx x^x")
        #expect(derivative.tree?.latex.contains("x^{x}") == true && derivative.tree?.latex.contains("\\ln") == true,
                Comment(rawValue: derivative.text))
        let higher = await engine.evaluate("d³/dx³ sin x")
        #expect(higher.text == "−cos(x)", Comment(rawValue: higher.text))
        let integral = await engine.evaluate("∫ 0..1 e^(-x²)")
        #expect(!integral.approximate && integral.text == "√(π) ⋅ erf(1) ∕ 2" && integral.note == nil)
        #expect((await engine.evaluate("1+i to polar")).text == "√2∠(π/4)")
    }

    @Test(arguments: [
        "1\t2\n3\t4", "[[1 2]\n [3 4]]", "array([[1, 2], [3, 4]])",
        #"\begin{bmatrix}1 & 2 \\ 3 & 4\end{bmatrix}"#
    ])
    func pastedMatrices(_ input: String) async {
        guard case .input(let matrix) = Reading.matrixPaste(input) else { Issue.record("Matrix paste failed"); return }
        let answer = await Engine().evaluate(matrix)
        #expect(!answer.isError && answer.text == "[1  2; 3  4]", Comment(rawValue: answer.message ?? answer.text))
    }

    @Test func factorsEigenvaluesAndPlot() async throws {
        let engine = Engine()
        #expect((await engine.evaluate("factor x^4 - 1 over ℤ")).text.contains("x² + 1"))
        #expect((await engine.evaluate("factor x^2 - 2 over ℝ")).text.contains("√(2)"))
        #expect((await engine.evaluate("factor x^4 - 1 over ℂ")).text.contains("x + i"))
        let eig = await engine.evaluate("eig([1 2; 3 4])")
        #expect(eig.approximate && eig.text.contains("5.372281") && eig.text.contains("−0.372281"))
        let repeated = await engine.evaluate("eig([2 0; 0 2])")
        #expect(!repeated.approximate && repeated.text == "[2  2]")
        let quintic = await engine.evaluate("eig([0 0 0 0 1; 1 0 0 0 1; 0 1 0 0 0; 0 0 1 0 0; 0 0 0 1 0])")
        guard case .vector(let eigenvalues) = quintic.tree else { Issue.record("Eigenvalues missing"); return }
        #expect(eigenvalues.count == 5 && quintic.approximate && quintic.text.contains("1.167304"))
        let plot = await engine.evaluate("plot sin(x)/x, cos(x), 1/x")
        guard case .plot(let curves) = plot.tree else { Issue.record("Plot data missing"); return }
        #expect(curves.count == 3)
        #expect(curves[1].segments.flatMap { $0 }.count > 40)
        #expect(curves[2].segments.allSatisfy { !($0[0].x < 0 && $0.last!.x > 0) })
    }
    @Test(arguments: [
        ("d/dx(x^3) at x=2", "12"), ("d/dt t^2", "2t"), ("∫ 0..1 t² dt", "1 ∕ 3"),
        ("∫ 0..∞ sin(x)/x", "π ∕ 2"), ("atan(1)*4", "π"), ("atan2(1,-1) to deg", "135°"),
        ("atan2(1,-√3)", "(5 ∕ 6) ⋅ π"), ("5 cm+3 cm", "8 cm"), ("5 cm^2", "5 cm²"), ("1000 m", "1000 m"),
        ("10 J/°C * 5 °C", "50 J"), ("x≡2 (mod 3), x≡3 (mod 5)", "[8  15]"),
        ("x≡2 mod 3, x≡3 mod 5", "[8  15]"), ("x≡2 (3)", "[2  3]"),
        ("sigma(12)", "28"), ("sigma(2^64)", "36893488147419103231"),
        ("phi(1e18+9)", "1000000000000000008"), ("tau(12)", "6"),
        ("fib(1e18) % (1e9+7)", "209783453"), ("inv([1 2; 3 4]) mod 5", "[3  1; 4  2]"),
        ("eig([1 1; -1 3])", "[2  2]"), ("eig([1])", "1"),
        ("null([1 1 1])", "[−1  1  0; −1  0  1]"), ("solve x^2=4 for x", "x = ±2")
    ])
    func correctedReadings(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        #expect(!answer.isError && answer.text == expected, "\(input) → \(answer.text), \(answer.message ?? "")")
    }

    @Test(arguments: ["plot sin(x)/x", "plot tan(x)", "plot x^2", "plot sin x", "PLOT sin(x)", "plot sin(y)", "plot z^2", "plot(t^2)", "plot sin(θ)"])
    func singleCurvePlot(_ input: String) async {
        let answer = await Engine().evaluate(input)
        guard case .plot(let curves) = answer.tree else { Issue.record("No curve for \(input)"); return }
        #expect(curves.count == 1 && !answer.isError)
    }

    @Test func mathReviewRegressions() async {
        let engine = Engine()
        for input in ["sin x = 2", "e^x = -1"] {
            let answer = await engine.evaluate(input)
            #expect(!answer.isError && answer.text.isEmpty && answer.diagnostic?.fix?.label == "Show complex solutions")
            if let fix = answer.diagnostic?.fix, let range = Range(fix.range, in: input) {
                let resolved = input.replacingCharacters(in: range, with: fix.replacement)
                #expect(!(await engine.evaluate(resolved)).text.isEmpty)
            }
        }
        let periodic = await engine.evaluate("sin x = x/20")
        guard case .solutions(_, _, let roots, _) = periodic.tree else { Issue.record("Numeric roots missing"); return }
        #expect(roots.count == 11 && periodic.note == "11 candidates in −20…20")
        #expect((await engine.evaluate("x/x = 1")).text == "x ∈ ℝ ∖ {0}")
        #expect((await engine.evaluate("x mod 3 = 1")).message == "Solutions repeat modulo 3")
        #expect((await engine.evaluate("lim x->0 sin(x)/x")).diagnostic?.fix == nil)
        #expect((await engine.evaluate("limit sin(x)/x as x->0")).message == "Write limit(f, x, a)")
        for input in ["-10 °C + 20 °F", "20 °F + -10 °C", "(1-1)^0", "sin(0)^0", "ctz(2^65)",
                      "fib(1e18)+1 mod 1e9+7", "fib(1e18) % 1e9+7", "[1 2; 3]", "stdev(5)"] {
            #expect((await engine.evaluate(input)).isError, Comment(rawValue: input))
        }
        for input in ["J/°C", "W/(m·°C)", "0.5 W/(m*°C)", "factor x^2 - 2 over R", "factor x^4 - 1 over C"] {
            #expect(!(await engine.evaluate(input)).isError, Comment(rawValue: input))
        }
        let complexQuadratic = await engine.evaluate("factor x^2+x+1 over C")
        #expect(complexQuadratic.text.contains("i") && complexQuadratic.text.contains("√(3)") && !complexQuadratic.text.contains("√(−"),
                Comment(rawValue: complexQuadratic.text))
        #expect((await engine.evaluate("factor((2^61-1)^2)")).text.hasSuffix("²"))
        #expect((await engine.evaluate("99995", form: .scientific)).text == "1.000E5")
        for input in ["∫ 0..1 ln(x)*cos(x)", "∫ 0..∞ e^(-x^2)*cos(x)",
                      "∫ 0..1 x^x", "∫ 0..1 sqrt(x)*e^(-x)"] {
            let answer = await engine.evaluate(input)
            #expect(!answer.isError && answer.approximate && answer.note?.hasPrefix("estimated error < 10") == true,
                    Comment(rawValue: "\(input): \(answer.text) \(answer.message ?? "")"))
        }
        let namedVariable = await engine.evaluate("∫ 0..1 e^(-t^2) dt")
        #expect(!namedVariable.approximate && namedVariable.text == "√(π) ⋅ erf(1) ∕ 2")
        #expect((await engine.evaluate("∫ 0..∞ sin x")).isError)
    }

    @Test(arguments: [
        ("1\t2\t3", "[1, 2, 3]"), ("1\n2\n3", "[[1], [2], [3]]"),
        ("np.array([[1, 2], [3, 4]], dtype=np.int64)", "[1, 2; 3, 4]"),
        ("array([1, 2, 3])", "[1, 2, 3]"),
        (#"\left[\begin{matrix}1 & 2 \\ 3 & 4\end{matrix}\right]"#, "[1, 2; 3, 4]"),
        (#"\begin{array}{cc}\sqrt{2} & 2 \\ \pi & 4 \\ \end{array}"#, "[√(2), 2; π, 4]"),
        (#"\begin{vmatrix}1 & 2 \\ 3 & 4\end{vmatrix}"#, "det([1, 2; 3, 4])")
    ])
    func pasteStructure(_ input: String, _ expected: String) {
        guard case .input(let matrix) = Reading.matrixPaste(input) else { Issue.record("Matrix paste failed"); return }
        #expect(matrix == expected)
    }

    @Test func blankPasteNamesCell() {
        guard case .error(let message) = Reading.matrixPaste("1\t\n3\t4") else {
            Issue.record("Expected blank cell error")
            return
        }
        #expect(message == "Empty cell in the pasted matrix (row 1, column 2)")
    }

    @Test(arguments: [
        ("σ(-12)", "28"), ("phi(-5)", "4"), ("φ(0)", "0"), ("d(-12)", "6"),
        ("∫ 0..∞ 1/(1+x^2)", "π ∕ 2"), ("lim(sin(x)/x,x,0)", "1"),
        ("eig([1 1 0;0 1 0;1 0 1])", "[1  1  1]")
    ])
    func secondRoundExactResults(_ input: String, _ expected: String) async {
        let answer = await Engine().evaluate(input)
        #expect(!answer.isError && !answer.approximate && answer.text == expected,
                Comment(rawValue: "\(input): \(answer.text) \(answer.message ?? "")"))
    }

    @Test(arguments: [
        ("σ(0)", "σ(0) is undefined"), ("d(0)", "d(0) is undefined"),
        ("phi(2.5)", "phi needs a whole number"), ("fib(1e18) mod 0", "Can't take mod 0"),
        ("abs(x) = x", "Every x ≥ 0 is a solution"), ("floor(x) = x", "Every integer x is a solution")
    ])
    func secondRoundDiagnostics(_ input: String, _ expected: String) async {
        #expect(await Engine().evaluate(input).message == expected)
    }

    @Test func millionthFibonacciIsExact() async {
        let answer = await Engine().evaluate("fib(1e6)")
        #expect(!answer.isError && !answer.approximate && answer.isInteger)
        #expect(answer.decimalDigitCount == 208_988 && answer.text.count == 208_988)
        #expect(answer.text.hasPrefix("19532821287077577316") && answer.text.hasSuffix("68996526838242546875"))
    }

    @Test @MainActor func largeExactResultStaysCopyable() async {
        let model = barWithTestEditor()
        model.input = "fib(1e6)"
        await model.waitForEvaluation()
        #expect(model.answerTooLarge == "Too large to show · 208 988 digits")
        #expect(model.copyText?.count == 208_988)
        model.input = "1/0"
        await model.waitForEvaluation()
        #expect(model.answerTooLarge == "Too large to show · 208 988 digits")
        model.input = "fib(1e6)"
        await model.waitForEvaluation()
        model.submit()
        #expect(model.recent.first?.text == "Too large to show · 208 988 digits")
    }

    @Test func repeatedQuinticEigenvaluesKeepMultiplicity() async {
        let engine = Engine()
        let companion = ["0 0 0 0 1", "1 0 0 0 1", "0 1 0 0 0", "0 0 1 0 0", "0 0 0 1 0"]
        let zero = "0 0 0 0 0"
        let rows = companion.map { $0 + " " + zero } + companion.map { zero + " " + $0 }
        let answer = await engine.evaluate("eig([\(rows.joined(separator: ";"))])")
        guard case .vector(let roots) = answer.tree else { Issue.record("Repeated quintic roots missing"); return }
        #expect(!answer.isError && answer.approximate && roots.count == 10)
        #expect(Dictionary(grouping: roots, by: \.latex).values.map(\.count).sorted() == [2, 2, 2, 2, 2])
        let repeated = await engine.evaluate("eig([0 2 0 0;1 0 0 0;1 0 0 2;0 1 1 0])")
        #expect(repeated.approximate && repeated.text.contains("1.4142136"))
        let six = await engine.evaluate("eig([0 0 0 0 0 1;1 0 0 0 0 1;0 1 0 0 0 0;0 0 1 0 0 0;0 0 0 1 0 0;0 0 0 0 1 0])")
        guard case .vector(let values) = six.tree else { Issue.record("Six eigenvalues missing"); return }
        #expect(six.approximate && values.count == 6 && !six.text.contains("RootOf"))
    }

    @Test func pasteGroupsAndHeaders() {
        guard case .input(let matrix) = Reading.matrixPaste("1,000\t2\n3\t4") else {
            Issue.record("Expected grouped sheet paste")
            return
        }
        #expect(matrix == "[1000, 2; 3, 4]")
        guard case .error(let error) = Reading.matrixPaste("a\tb\n1\t2") else {
            Issue.record("Expected header error")
            return
        }
        #expect(error == "Text in the pasted matrix (row 1, column 1)")
    }

}
