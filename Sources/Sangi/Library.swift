/// Ordered by how useful each name is as a completion. The same signature supplies the template and argument hints.
struct LibraryEntry: Sendable {
    enum Operand: Sendable { case integer, matrix }
    let id: String
    let name: String
    let aliases: [String]
    let operand: Operand?
    let shipped: Bool
    let arguments: [String]
    let description: String
    let example: String
    let lastArgumentNote: String?
    let optionalArgument: String?
    let previewForm: AnswerForm

    init(_ signature: String, _ description: String, _ example: String, note: String? = nil, optionalArgument: String? = nil,
         name: String? = nil,
         id: String? = nil, aliases: [String] = [], operand: Operand? = nil, shipped: Bool = true,
         previewForm: AnswerForm = .exact) {
        let parts = signature.split(separator: " ").map(String.init)
        self.name = name ?? parts[0]
        self.id = id ?? self.name.lowercased()
        self.aliases = aliases
        self.operand = operand
        self.shipped = shipped
        arguments = Array(parts.dropFirst())
        self.description = description
        self.example = example
        lastArgumentNote = note
        self.optionalArgument = optionalArgument
        self.previewForm = previewForm
    }

    var template: String {
        arguments.isEmpty ? name : "\(name)(\(arguments.joined(separator: ", ")))"
    }

    static let entries: [Self] = [
        .init("factor n", "factor a number or polynomial", "factor(360)"),
        .init("factorial n", "product of 1 to n", "factorial(5)"),
        .init("fib n", "Fibonacci number", "fib(12)"),
        modularInverse,
        .init("integral f a b", "definite integral", "integral(x^2, 0, 1)"),
        .init("i", "imaginary unit", "i^2"),
        .init("sqrt x", "square root", "sqrt(8)"),
        .init("sin angle", "sine", "sin(pi/6)"),
        .init("cos angle", "cosine", "cos(pi/3)"),
        .init("tan angle", "tangent", "tan(pi/4)"),
        .init("ln x", "natural logarithm", "ln(e)"),
        .init("log x base", "logarithm in a given base", "log(81, 3)"),
        .init("log2 x", "base-2 logarithm", "log2(8)"),
        .init("log10 x", "base-10 logarithm", "log10(100)"),
        .init("exp x", "natural exponential", "exp(0)"),
        .init("pi", "circle constant", "sin(pi/2)"),
        .init("e", "Euler’s number", "ln(e)"),
        .init("solve equation x", "solve an equation for a variable", "solve(x^2 = 4, x)"),
        .init("diff f x order", "differentiate with respect to a variable", "diff(x^3, x, 2)"),
        .init("limit f x a", "limit as x approaches a, optionally from the left or right",
              "limit(sin(x)/x, x, 0)", note: "is the approach point · then optionally left or right",
              optionalArgument: Words.limitDirections.keys.sorted().joined(separator: " or "), aliases: ["lim"]),
        .init("sum f k=a..b", "add terms over a finite range", "sum(k^2, k=1..10)"),
        .init("product f k=a..b", "multiply terms over a finite range", "product(k, k=1..5)"),
        .init("expand f", "multiply out an expression", "expand((x+1)^3)"),
        .init("simplify f", "simplify an expression", "simplify(sin(x)^2 + cos(x)^2)"),
        .init("gcd a b", "greatest common divisor", "gcd(12, 18)"),
        .init("lcm a b", "least common multiple", "lcm(12, 18)"),
        .init("mod a m", "nonnegative residue for positive m", "mod(-7, 3)", note: "is the modulus"),
        .init("pow a b m", "modular or element-wise power", "pow(2, 10^18, 7)", note: "is the modulus"),
        .init("isprime n", "test whether an integer is prime", "isprime(10^9+7)"),
        .init("divisors n", "list the positive divisors", "divisors(12)", previewForm: .list),
        .init("dsum n", "sum the positive divisors", "dsum(12)"),
        .init("dcount n", "count the positive divisors", "dcount(12)"),
        .init("phi n", "Euler’s totient", "phi(12)"),
        .init("nthprime n", "nth prime number", "nthprime(10)"),
        .init("nextprime n", "smallest prime > n", "nextprime(13)"),
        .init("prevprime n", "largest prime < n", "prevprime(97)"),
        .init("nCr n r", "unordered choices", "nCr(5, 2)", aliases: ["choose"]),
        .init("nPr n r", "ordered choices", "nPr(5, 2)", aliases: ["perm"]),
        .init("catalan n", "nth Catalan number", "catalan(4)"),
        .init("factorial2 n", "product of every second integer", "factorial2(7)"),
        .init("div a b", "integer division toward zero", "div(7, 3)"),
        .init("floor x", "round down", "floor(-1.2)"),
        .init("ceil x", "round up", "ceil(-1.2)"),
        .init("round x", "round to the nearest integer", "round(2.7)"),
        .init("abs x", "absolute value or magnitude", "abs(-3)"),
        .init("gamma x", "gamma function", "gamma(5)"),
        .init("erf x", "error function", "erf(1)"),
        .init("asin x", "inverse sine", "asin(1/2)"),
        .init("acos x", "inverse cosine", "acos(1/2)"),
        .init("atan x", "inverse tangent", "atan(1)"),
        .init("sinh x", "hyperbolic sine", "sinh(1)"),
        .init("cosh x", "hyperbolic cosine", "cosh(1)"),
        .init("tanh x", "hyperbolic tangent", "tanh(1)"),
        .init("re z", "real part", "re(3 + 4i)"),
        .init("im z", "imaginary part", "im(3 + 4i)"),
        .init("arg z", "principal complex angle", "arg(i)"),
        .init("conj z", "complex conjugate", "conj(3 + 4i)"),
        .init("cis angle", "unit complex number at an angle", "cis(pi/2)"),
        .init("det matrix", "matrix determinant", "det([1, 2; 3, 4])"),
        .init("rref matrix", "reduced row echelon form", "rref([1, 2; 2, 4])", previewForm: .rref),
        .init("transpose matrix", "swap matrix rows and columns", "transpose([1, 2; 3, 4])"),
        .init("mean values", "arithmetic mean", "mean(1, 2, 6)", aliases: ["avg", "average"]),
        .init("median values", "middle value of a sample", "median(1, 3, 8)"),
        .init("stdev values", "sample standard deviation", "stdev(1, 2, 3)"),
        .init("pstdev values", "population standard deviation", "pstdev(1, 2, 3)", aliases: ["stdevp"]),
        .init("var values", "sample variance, divisor n − 1", "var([1,2,3])", aliases: ["variance"]),
        .init("pvar values", "population variance, divisor n", "pvar([1,2,3])", aliases: ["varp"]),
        .init("cov x y", "sample covariance, divisor n − 1", "cov([1,2,3],[3,2,1])", aliases: ["covar"]),
        .init("pcov x y", "population covariance, divisor n", "pcov([1,2,3],[3,2,1])"),
        .init("linreg x y", "least-squares line fit", "linreg([1,2,3],[2,4,6])"),
        .init("weightedmean values weights", "mean with nonnegative weights", "weightedmean([10,20],[1,3])"),
        .init("percentile data percent method", "percentile from 0 to 100, method 7 by default", "percentile([1,2,3,4], 25)",
              note: "is optional (1–9)"),
        .init("quantile data p", "quantile from 0 to 1", "quantile([1,2,3,4],0.25)"),
        .init("normcdf x mean sd", "normal cumulative probability", "normcdf(0, 0, 1)"),
        .init("normsf x mean sd", "normal upper tail, 1 − cdf", "normsf(10, 0, 1)"),
        .init("normpdf x mean sd", "normal density (mean 0, sd 1 default)", "normpdf(0)",
              note: "must be positive · defaults to 1"),
        .init("norminv p mean sd", "normal quantile (mean 0, sd 1 default)", "norminv(1/2, 3, 1)",
              note: "must be positive · defaults to 1", aliases: ["invnorm"]),
        .init("binompmf k n p", "probability of exactly k successes", "binompmf(3, 10, 1/2)",
              note: "is the success probability (0–1)"),
        .init("binomcdf k n p", "probability of at most k successes", "binomcdf(3, 10, 1/2)",
              note: "is the success probability (0–1)"),
        .init("poissonpmf k rate", "probability of exactly k events", "poissonpmf(0, 0)",
              note: "is the mean event count (≥ 0)"),
        .init("poissoncdf k rate", "probability of at most k events", "poissoncdf(3, 2)",
              note: "is the mean event count (≥ 0)"),
        .init("hex digits", "read hexadecimal digits", "hex(FF)"),
        .init("bin digits", "read binary digits", "bin(1011)"),
        .init("oct digits", "read octal digits", "oct(377)"),
        .init("base digits radix", "read digits in a given base", "base(101, 3)"),
        .init("xor a b", "bitwise exclusive or", "xor(5, 3)"),
        .init("shift n bits", "shift left if positive, right if negative", "shift(3, 4)"),
        .init("popcount n", "count set bits", "popcount(255)"),
        .init("bitcmp n width", "flip bits at a given width", "bitcmp(5, 4)"),
        .init("fromtwos bits width", "decode a signed two’s complement word", "fromtwos(0b11010110, 8)"),
        .init("nounit quantity", "strip units from a quantity", "nounit(5 kg)"),
        .init("atan2 y x", "angle in the correct quadrant", "atan2(1, -1)"),
        .init("egcd a b", "greatest divisor and Bézout coefficients", "egcd(30, 12)", previewForm: .bezout),
        .init("crt residues moduli", "combine congruence pairs or vectors",
              "crt([2, 3, 2], [3, 5, 7])", previewForm: .congruence),
        .init("clz n width", "count leading zero bits", "clz(12, 8)"),
        .init("ctz n width", "count trailing zero bits", "ctz(12, 8)"),
        .init("rank matrix", "matrix rank", "rank([1, 2; 2, 4])", aliases: ["rk"]),
        .init("nullspace matrix", "basis vectors as rows", "nullspace([1, 2; 2, 4])", aliases: ["null", "kernel"], previewForm: .basis),
        .init("linsolve matrix rhs", "solve an exact linear system", "linsolve([1,2;2,4],[3,6])", previewForm: .solutions),
        .init("charpoly matrix variable", "characteristic polynomial of a matrix",
              "charpoly([1,2;3,4], λ)", note: "defaults to λ"),
        .init("trace matrix", "sum the main diagonal of a square matrix", "trace([1,2;3,4])"),
        .init("conjtranspose matrix", "take the conjugate transpose", "conjtranspose([1+i,2;3,i])"),
        .init("corr x y", "pearson correlation", "corr([1,2,3],[2,3,5])", aliases: ["cor", "correl", "pearson"]),
        .init("nsolve f x lo hi", "find a real root on an interval", "nsolve(cos(x)=x, x, 0, 1)", previewForm: .decimal),
        .init("eig matrix", "eigenvalues with multiplicity", "eig([1, 2; 3, 4])", aliases: ["eigvals", "eigenvalues"]),
        .init("dot a b", "sum of component products", "dot([1,2],[3,4])"),
        .init("cross a b", "cross product of two 3D vectors", "cross([1,0,0],[0,1,0])"),
        .init("norm vector", "Euclidean length", "norm([3,4])"),
        .init("plot", "graph one or more functions of x", "plot sin(x)/x, cos(x)"),
        .init("together f", "combine a rational expression", "together(1/(x+1)+1/(x-1))"),
        .init("cancel f", "reduce a fraction and show exclusions", "cancel((x^2-1)/(x-1))"),
        .init("apart f", "split into partial fractions", "apart(1/(x^2-1))"),
        .init("coefficients f x", "list coefficients in descending powers", "coefficients(3x^2-2, x)"),
        .init("collect f x", "group terms by powers of a variable", "collect(x^2*y+x^2*z+x*y+1, x)", previewForm: .collected),
        .init("quotient f g", "polynomial division quotient", "quotient(x^2-1,x-1)"),
        .init("remainder f g", "polynomial division remainder", "remainder(x^2+1,x-1)"),
        .init("divrem f g", "returns [quotient, remainder]", "divrem(x^2+1,x-1)"),
        .init("zeros f", "find the real zeros in the domain", "zeros(x^2-4)"),
        .init("fpart x", "fractional part", "fpart(-8/3)", aliases: ["frac"]),
        .init("isqrt n", "floor of the square root", "isqrt(27)"),
        .init("idivrem a b", "truncated quotient and remainder", "idivrem(-17, 5)", previewForm: .tuple),
        .init("iroot n k", "floor of the kth root", "iroot(28, 3)", note: "is a positive whole number"),
        .init("issquare n", "test for a perfect square", "issquare(36)"),
        .init("taylor f x a n", "Taylor series through degree n", "taylor(exp(x), x, 0, 3)",
              note: "is the degree (0–32)", aliases: ["series", "maclaurin"], previewForm: .series),
        .init("integrate f x", "antiderivative with respect to x", "integrate(x^2, x)"),
        .init("interpolate points x", "polynomial through points", "interpolate([0,1;1,2;2,5], x)", note: "defaults to x"),
        .init("domain f x", "real domain of a rational expression", "domain((x^2-1)/(x-1),x)", previewForm: .intervals),
        .init("condense f", "combine logs with the same valid base", "condense(ln(2)+ln(3))"),
        .init("rem a b", "remainder after truncating division", "rem(-17, 5)"),
        .init("date year month day", "Gregorian calendar date", "date(2024,2,29) + 1 day", previewForm: .date),
        .init("days start end", "whole days between dates", "days(date(2024,2,28),date(2024,3,1))"),
        .init("distance p q", "euclidean distance between points", "distance([0,0],[3,4])", aliases: ["dist"]),
        .init("hypot a b", "hypotenuse from two legs", "hypot(3,4)"),
    ]

    private static let modularInverse = Self("inv a m", "modular or matrix inverse", "inv(3, 7)",
                                             note: "is the modulus", id: "inverse-modular", operand: .integer)
    static let inverseOverloads: [Self] = [
        .init("inv matrix", "matrix inverse", "inv([1 2; 3 4])", id: "inverse-matrix", operand: .matrix),
        .init("inv matrix m", "matrix inverse modulo m", "inv([1 2; 3 4],5)", note: "is the modulus",
              id: "inverse-matrix-modular", operand: .matrix),
    ]
    static let inverseCompletions = [inverseOverloads[0], modularInverse, inverseOverloads[1]]
    static let bySpelling = Dictionary(grouping: (entries + inverseOverloads).flatMap { entry in
        ([entry.name] + entry.aliases).map { ($0.lowercased(), entry) }
    }, by: { $0.0 }).mapValues { $0.map(\.1) }
    static let byName = bySpelling.compactMapValues(\.first)
}
