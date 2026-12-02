#!/opt/homebrew/bin/python3.14
"""Compare the Sangi JSON stream with independently constructed SymPy results."""
import argparse
import ast
from collections import Counter
from dataclasses import dataclass
from decimal import Decimal
import json
import math
from pathlib import Path
import random
import re
import subprocess
import sys

try:
    import sympy as s
except ModuleNotFoundError as error:
    if error.name != "sympy":
        raise
    print("fuzz: UNRUN (SymPy missing)")
    raise SystemExit(0)


x, y = s.symbols("x y", real=True)
SUPERSCRIPTS = str.maketrans("⁻⁺⁰¹²³⁴⁵⁶⁷⁸⁹", "-+0123456789")


def read_math(source):
    """Read scalar arithmetic, x/y, square roots, and tuples/lists of those values."""
    if len(source) > 4096:
        raise ValueError("answer exceeds oracle grammar limit")
    source = re.sub(r"\s*×\s*10([⁻⁺⁰¹²³⁴⁵⁶⁷⁸⁹]+)",
                    lambda match: "e" + match[1].translate(SUPERSCRIPTS), source)
    source = source.translate(str.maketrans({"−": "-", "∕": "/", "×": "*", "·": "*", "^": "**", " ": ""}))
    source = source.strip()
    root = ast.parse(source, mode="eval")

    def read(node, inside_power=False):
        match node:
            case ast.Constant(value=value) if type(value) is int and value.bit_length() <= 256:
                return s.Integer(value)
            case ast.Constant(value=value) if type(value) is float and math.isfinite(value):
                # Parse the literal, never the binary float produced by the AST.
                literal = Decimal(ast.get_source_segment(source, node))
                if abs(literal.as_tuple().exponent) <= 128:
                    return s.Rational(str(literal))
            case ast.Name(id="x"):
                return x
            case ast.Name(id="y"):
                return y
            case ast.UnaryOp(op=ast.USub(), operand=arg):
                return -read(arg, inside_power)
            case ast.UnaryOp(op=ast.UAdd(), operand=arg):
                return read(arg, inside_power)
            case ast.Call(func=ast.Name(id="sqrt"), args=[arg], keywords=[]):
                return s.sqrt(read(arg, inside_power))
            case ast.BinOp(left=left, op=ast.Pow(), right=right) if not inside_power:
                a, b = read(left, True), read(right, True)
                if b.is_Rational and abs(b.p) <= 128 and b.q <= 16:
                    return a**b
            case ast.BinOp(left=left, op=op, right=right):
                a, b = read(left, inside_power), read(right, inside_power)
                match op:
                    case ast.Add():
                        return a + b
                    case ast.Sub():
                        return a - b
                    case ast.Mult():
                        return a * b
                    case ast.Div():
                        return a / b
            case ast.List(elts=items) | ast.Tuple(elts=items):
                return [read(item, inside_power) for item in items]
        raise ValueError(f"unsupported answer syntax: {ast.dump(node)}")

    return read(root.body)


@dataclass(frozen=True)
class Case:
    family: str
    source: str
    expected: object
    poles: tuple[tuple[int, bool], ...] = ()


def matrix_input(matrix):
    return "[" + ";".join(",".join(map(str, row)) for row in matrix.tolist()) + "]"


def cases(count, rng):
    for i in range(count):
        a, b, c = (rng.randint(-20, 20) for _ in range(3))
        p, q = (rng.randint(1, 20) for _ in range(2))
        pole, hole = rng.sample(range(-9, 10), 2)
        matrix = s.Matrix([[a, b], [c, q]])
        match i % 20:
            case 0:
                yield Case("arithmetic", f"({a}+{b})*{c} - ({b})/{q}", (a + b) * c - s.Rational(b, q))
            case 1:
                exponent = p % 9 - 4
                yield Case("powers", f"({a or 1}/{q})^{exponent}", s.Rational(a or 1, q)**exponent)
            case 2:
                yield Case("radicals", f"sqrt({p}*{q}) + cbrt({a}) as decimal",
                           s.sqrt(p * q) + s.real_root(a, 3))
            case 3:
                name, function = rng.choice([("sin", s.sin), ("cos", s.cos), ("tan", s.tan)])
                angle = s.Rational(2 * a + 1, 60) * s.pi
                yield Case("trig", f"{name}(({2 * a + 1})*pi/60) as decimal", function(angle))
            case 4:
                yield Case("log-exp", f"ln({p}/{q}) + exp({a}/10) as decimal",
                           s.log(s.Rational(p, q)) + s.exp(s.Rational(a, 10)))
            case 5:
                yield Case("factorial", f"{p}! / {q}!", s.factorial(p) / s.factorial(q))
            case 6:
                yield Case("gcd-lcm", f"gcd({a},{b},{c}) + lcm({a},{b})",
                           s.gcd_list([a, b, c]) + s.ilcm(a, b))
            case 7:
                yield Case("mod", f"{a} mod {q}", s.Integer(a % q))
            case 8:
                expression = a * x**(p % 5 + 1) + b * x + c
                yield Case("derivative", f"d/dx ({a}*x^{p % 5 + 1} + {b}*x + {c}) at x = {q}",
                           s.diff(expression, x).subs(x, q))
            case 9:
                yield Case("integral", f"∫ {a % 4}..{p % 5 + 5} ({b}*x^{q % 4 + 1} + {c}*x)",
                           s.integrate(b * x**(q % 4 + 1) + c * x, (x, a % 4, p % 5 + 5)))
            case 10:
                expression = (x - a) * (x - b) * (x - c)
                yield Case("roots", f"solve (x-({a}))*(x-({b}))*(x-({c}))=0", s.solve(expression, x))
            case 11:
                yield Case("roots", f"solve x^2 + ({a})*x + ({b}) = 0", s.solve(x**2 + a * x + b, x))
            case 12:
                yield Case("combined", f"((x-({hole}))*(x-({pole + 1})))/((x-({hole}))*(x-({pole}))^2) as combined",
                           (x - pole - 1) / (x - pole)**2, ((pole, False), (hole, True)))
            case 13:
                yield Case("partial-fractions", f"1/((x-({hole}))*(x-({pole}))^2) as partial fractions",
                           1 / ((x - hole) * (x - pole)**2), ((pole, False), (hole, False)))
            case 14:
                expression = p * (x - a) * (x - b)**2
                source = str(s.expand(expression)).replace("**", "^")
                yield Case("factored", f"{source} as factored", expression)
            case 15:
                yield Case("expanded", f"(({p}*x+({a}))*(x-({b}))^2) as expanded",
                           (p * x + a) * (x - b)**2)
            case 16:
                yield Case("determinant", f"det({matrix_input(matrix)})", matrix.det())
            case 17:
                if matrix.det() == 0:
                    matrix[1, 1] += 1
                    if matrix.det() == 0:
                        matrix[0, 0] = 1
                yield Case("inverse", f"inv({matrix_input(matrix)})", matrix)
            case 18:
                if (i // 20) % 2:
                    matrix = s.Matrix([[0, p, a], [0, 2 * p, 2 * a]])
                yield Case("rref", f"rref({matrix_input(matrix)})", matrix)
            case 19:
                matrix = s.Matrix([[p, a, b], [2 * p, 2 * a, 2 * b]])
                yield Case("nullspace", f"nullspace({matrix_input(matrix)})", matrix)


def v12_cases(count, rng):
    relations = {">": s.Gt, ">=": s.Ge, "<": s.Lt, "<=": s.Le}
    for i in range(count):
        a, b, c, d = rng.sample(range(-6, 7), 4)
        match i % 6:
            case 0:
                n = rng.randint(2, 4)
                rank = rng.randrange(n + 1)
                # Vary nullspace dimension, row count and free column positions.
                coefficients = [s.Rational(rng.randint(-4, 4), rng.randint(1, 3)) for _ in range(n * rank)]
                rows = s.Matrix(rank, n, coefficients)
                matrix = rows.col_join(s.zeros(1, n))
                if rank:
                    matrix[-1, :] = s.ones(1, rank) * rows
                rhs = matrix * s.Matrix([s.Rational(rng.randint(-5, 5), 2) for _ in range(n)])
                if i % 5 == 0:
                    rhs[-1] += 1
                vector = "[" + ",".join(map(str, rhs)) + "]"
                yield Case("linear-solve", f"linsolve({matrix_input(matrix)},{vector})", (matrix, rhs))
            case 1:
                operator = rng.choice(list(relations))
                p, q = rng.randint(0, 3), rng.randint(0, 3)
                n, m = rng.randint(0, 2), rng.randint(0, 2)
                scale = a or 1
                # Keep uncancelled poles and holes from common factors in the oracle.
                numerator = scale * (x - b)**p * (x - c)**q * (x - d)**n
                denominator = (x - d)**m
                cuts = {cut for cut, degree in ((b, p), (c, q), (d, max(n, m))) if degree}
                if (i // 6) % 5 == 0:
                    numerator *= (x - b)**2 - 2
                    cuts.update([b - s.sqrt(2), b + s.sqrt(2)])
                left, right = (str(value).replace("**", "^") for value in (numerator, denominator))
                yield Case("inequality", f"solve(({left})/({right}){operator}0,x)",
                           (numerator, denominator, relations[operator], cuts))
            case 2:
                lead = s.Rational(a or 1, rng.randint(1, 4))
                form = rng.choice(["vertex form", "horner form", "collected in x", "collected in y"])
                polynomial = lead * x**2 + b * x + c
                if form == "horner form":
                    polynomial = lead * x**5 + b * x**3 + c * x + d
                if form.startswith("collected"):
                    polynomial = lead * x**2 * (y + 1) + b * x * y**2 + c * x * y + d * y
                source = str(s.expand(polynomial)).replace("**", "^")
                yield Case("polynomial-views", f"{source} as {form}", (polynomial, form.split()[0]))
            case 3:
                points = [(s.Rational(k, rng.randint(1, 3)), s.Rational(rng.randint(-12, 12), 3))
                          for k in rng.sample(range(1, 15), rng.randint(2, 6))]
                # Ensure distinct abscissas even after denominators are reduced.
                points = list(dict(points).items())
                if len(points) < 2:
                    points.append((0, a))
                rng.shuffle(points)
                source = matrix_input(s.Matrix(points))
                yield Case("interpolation", f"interpolate({source},x)", points)
            case 4:
                order = rng.randint(0, 7)
                center = rng.choice([s.Integer(0), s.Rational(1, 2), s.Integer(a)])
                shift = x - center
                literal = f"(x-({center}))"
                kind = rng.choice(["exp", "sin", "cos", "ln", "reciprocal"])
                if kind == "ln":
                    source, expression = f"ln(1+{literal})", s.log(1 + shift)
                elif kind == "reciprocal":
                    source, expression = f"1/(1-{literal})", 1 / (1 - shift)
                else:
                    source, expression = f"{kind}({literal})", getattr(s, kind)(shift)
                yield Case("series", f"taylor({source},x,{center},{order})", (expression, center, order))
            case 5:
                modulus = rng.randint(2, 10)
                exponent = rng.randint(-5, 12)
                matrix = s.Matrix([[a, b], [c, d]])
                if i % 4 == 1:
                    matrix = s.Matrix([[1 + a * b, a], [b, 1]])
                yield Case("modular-power", f"{matrix_input(matrix)}^{exponent} mod {modulus}",
                           (matrix, exponent, modulus))


def verify_linear(copy, status, matrix, rhs):
    rank = matrix.rank()
    if matrix.row_join(rhs).rank() != rank:
        return copy is None and (status["coverage"], status["code"]) == ("proved-empty", "proved-empty")
    if status["coverage"] != "complete" or status["code"] is not None or not isinstance(copy, str):
        return False
    family, _, condition = copy.partition("  (")
    particular, *directions = family.split(" + ")
    vectors, parameters = [], []
    for term in directions:
        match = re.fullmatch(r"(t[0-9]*)(\[[^\[\]]+\])", term)
        if not match:
            return False
        parameters.append(match[1])
        vectors.append(read_math(match[2]))
    expected_condition = ", ".join(parameters) + " ∈ ℝ)" if parameters else ""
    if condition != expected_condition or len(set(parameters)) != len(parameters):
        return False
    point = s.Matrix(read_math(particular))
    basis = s.Matrix(matrix.cols, 0, []) if not vectors else s.Matrix(vectors).T
    return (point.shape == (matrix.cols, 1)
            and all(value.is_Rational for value in [*point, *basis])
            and matrix * point == rhs
            and basis.shape == (matrix.cols, matrix.cols - rank)
            and basis.rank() == basis.cols and matrix * basis == s.zeros(matrix.rows, basis.cols))


def verify_inequality(copy, status, conditions, numerator, denominator, relation, cuts):
    poles = s.Poly(denominator, x).sqf_part().monic()
    for condition in conditions:
        predicate = condition["predicate"]
        if condition["vanished"]:
            return False
        if predicate["kind"] == "notEqual" and predicate["symbol"] == "x":
            guard = x - read_math(predicate["value"])
        elif predicate["kind"] == "nonzero":
            guard = read_math(predicate["expression"])
        else:
            return False
        if poles.degree() == 0 or s.Poly(guard, x).sqf_part().monic() != poles:
            return False
    if copy is None and (status["coverage"], status["code"]) == ("proved-empty", "proved-empty"):
        intervals = []
    elif copy == "R" and status["coverage"] == "proved-all" and status["code"] is None:
        intervals = [(-s.oo, s.oo, False, False)]
    elif isinstance(copy, str) and status["coverage"] == "complete" and status["code"] is None:
        intervals = []
        for part in copy.split(" union "):
            if part.startswith("{") and part.endswith("}"):
                point = read_math(part[1:-1])
                intervals.append((point, point, True, True))
                continue
            match = re.fullmatch(r"([\[(])([^,]+), ([^,]+)([\])])", part)
            if not match:
                return False
            lo = -s.oo if match[2] == "-inf" else read_math(match[2])
            hi = s.oo if match[3] == "inf" else read_math(match[3])
            if lo >= hi or lo == -s.oo and match[1] == "[" or hi == s.oo and match[4] == "]":
                return False
            intervals.append((lo, hi, match[1] == "[", match[4] == "]"))
    else:
        return False
    bounds = sorted({*cuts, *(end for lo, hi, _, _ in intervals for end in (lo, hi) if end.is_finite)})
    samples = [*bounds, *((a + b) / 2 for a, b in zip(bounds, bounds[1:]))]
    samples.extend([bounds[0] - 1, bounds[-1] + 1] if bounds else [0])
    for point in samples:
        den = denominator.subs(x, point)
        expected = den != 0 and bool(relation(s.cancel(numerator.subs(x, point) / den), 0))
        actual = any((lo < point or lo == point and lc) and (point < hi or point == hi and rc)
                     for lo, hi, lc, rc in intervals)
        if actual != expected:
            return False
    return True


def verify_v12(case, row):
    status, copy = row["status"], row["copy"]
    if status["request"] != "completed":
        return False
    if case.family == "modular-power":
        matrix, exponent, modulus = case.expected
        if exponent < 0 and math.gcd(int(matrix.det()), modulus) != 1:
            return status["validity"] == "undefined" and status["code"] == "undefined" and copy is None
    if status["validity"] != "valid":
        return False
    expected_fidelity = "exact" if copy is not None else None
    if row["displayFidelity"] != expected_fidelity or row["retainedFidelity"] != "exact":
        return False
    if case.family == "inequality":
        return row["selectedForm"] == ("intervals" if copy is not None else None) and verify_inequality(
            copy, status, row["conditions"], *case.expected)
    if row["conditions"]:
        return False
    if case.family == "linear-solve":
        return row["selectedForm"] == ("solutions" if copy is not None else None) and verify_linear(
            copy, status, *case.expected)
    if status["coverage"] != "complete" or status["code"] is not None or not isinstance(copy, str):
        return False

    match case.family:
        case "polynomial-views":
            polynomial, form = case.expected
            return row["selectedForm"] == form and s.cancel(read_math(copy) - polynomial) == 0
        case "interpolation":
            actual = s.Poly(read_math(copy), x)
            return (actual.degree() < len(case.expected)
                    and all(actual.eval(at) == value for at, value in case.expected))
        case "series":
            expression, center, order = case.expected
            body, _, tail = copy.rpartition("O(")
            if not tail.endswith(")") or row["selectedForm"] != "series":
                return False
            polynomial = body.rstrip().removesuffix("+").strip()
            actual = read_math(polynomial) if polynomial else 0
            expected = s.series(expression, x, center, order + 1).removeO()
            return (s.cancel(actual - expected) == 0
                    and s.cancel(read_math(tail[:-1]) - (x - center)**(order + 1)) == 0)
        case "modular-power":
            if exponent < 0:
                matrix = matrix.inv_mod(modulus)
            expected = s.eye(matrix.rows)
            for _ in range(abs(exponent)):
                expected = (expected * matrix).applyfunc(lambda value: value % modulus)
            return row["selectedForm"] == "residues" and s.Matrix(read_math(copy)) == expected
    return False


def verify(case, row):
    status = row["status"]
    if status["validity"] != "valid" or status["request"] != "completed":
        return False
    if case.family == "roots" and not case.expected:
        return (status["coverage"] == "proved-empty" and status["code"] == "proved-empty"
                and row["copy"] is None)
    if status["coverage"] != "complete" or status["code"] is not None or not isinstance(row["copy"], str):
        return False
    numeric = case.family in {"radicals", "trig", "log-exp"}
    form = "decimal" if numeric else case.family
    if form in {"decimal", "combined", "partial-fractions", "factored", "expanded"}:
        if row["requestedForm"] != form or row["selectedForm"] != form:
            return False

    copy = row["copy"]
    expression, _, copied_conditions = copy.partition("  (")
    if case.poles:
        conditions = row["conditions"]
        actual_poles = {(read_math(item["predicate"]["value"]), item["vanished"], item["text"])
                        for item in conditions
                        if item["predicate"]["kind"] == "notEqual" and item["predicate"]["symbol"] == "x"}
        expected_poles = {(pole, vanished, f"x ≠ {pole}".replace("-", "−"))
                          for pole, vanished in case.poles}
        if len(conditions) != len(case.poles) or actual_poles != expected_poles:
            return False
        visible = ", ".join(text for _, vanished, text in sorted(expected_poles) if vanished)
        if copied_conditions != (visible + ")" if visible else ""):
            return False
    elif row["conditions"] or copied_conditions:
        return False

    if case.family == "roots":
        if not expression.startswith("x = ") or row["displayFidelity"] != "exact":
            return False
        roots = [read_math(part) for part in expression.removeprefix("x = ").split(",")]
        return len(roots) == len(case.expected) and all(
            s.cancel(a - b) == 0 for a, b in zip(sorted(roots), sorted(case.expected), strict=True))

    rounded = expression.startswith("≈ ")
    expression = expression.removeprefix("≈ ")
    repeat = re.fullmatch(r"([−-]?)([0-9]+)\.([0-9]*)\(([0-9]+)\)", expression)
    if repeat and not rounded:
        sign, whole, prefix, digits = repeat.groups()
        actual = (s.Integer(whole) + s.Rational(int(prefix or "0"), 10**len(prefix)) +
                  s.Rational(int(digits), 10**len(prefix) * (10**len(digits) - 1)))
        if sign:
            actual = -actual
    else:
        actual = read_math(expression)

    if numeric:
        if row["displayFidelity"] == "exact":
            return not rounded and s.cancel(actual - case.expected) == 0
        literal = Decimal(expression.replace("−", "-").replace(" ", ""))
        # The Decimal form prints different precision for exact radicals and estimates.
        quantum = s.Rational(10)**literal.as_tuple().exponent
        reference = case.expected.evalf(40)
        difference = abs(actual - reference)
        return difference <= quantum / 2 and difference <= abs(reference) * s.Rational(5, 10**6)
    if rounded or row["displayFidelity"] != "exact":
        return False
    if case.family in {"inverse", "rref", "nullspace"}:
        matrix = case.expected
        if case.family == "nullspace" and actual and not isinstance(actual[0], list):
            actual = [actual]
        result = s.Matrix(actual)
        if case.family == "inverse":
            return matrix * result == s.eye(matrix.rows) and result * matrix == s.eye(matrix.rows)
        if case.family == "rref":
            return result == matrix.rref()[0]
        return (result.shape == (matrix.cols - matrix.rank(), matrix.cols)
                and result.rank() == result.rows and matrix * result.T == s.zeros(matrix.rows, result.rows))
    return s.cancel(actual - case.expected) == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=3000)
    parser.add_argument("--seed", type=int, default=7026)
    parser.add_argument("--v12", action="store_true", help="run the six v1.2 property families")
    parser.add_argument("--sangi", type=Path, default=Path(__file__).resolve().parents[1] / ".build/debug/Sangi")
    args = parser.parse_args()
    if args.count < 1:
        parser.error("--count must be positive")
    generate, check = (v12_cases, verify_v12) if args.v12 else (cases, verify)
    inputs = list(generate(args.count, random.Random(args.seed)))
    run = subprocess.run([args.sangi, "--eval", "--json", "-"],
                         input="".join(case.source + "\n" for case in inputs),
                         text=True, encoding="utf-8", capture_output=True, timeout=180)
    lines = run.stdout.splitlines()
    if run.returncode not in (0, 1) or run.stderr or len(lines) != len(inputs):
        sys.exit(f"fuzz: invalid evaluator stream (exit {run.returncode}, {len(lines)}/{len(inputs)} records)\n{run.stderr}")

    failures = 0
    families = Counter()
    for case, line in zip(inputs, lines, strict=True):
        families[case.family] += 1
        row = json.loads(line)
        if row.get("schemaVersion") != 1 or row.get("input") != case.source:
            sys.exit(f"fuzz: unexpected response for {case.source}: {line}")
        try:
            matches = check(case, row)
        except (ArithmeticError, KeyError, SyntaxError, TypeError, ValueError) as error:
            print(f"{case.source}: oracle rejected answer: {error}")
            matches = False
        if not matches:
            failures += 1
            print(f"{case.source}\t{row['copy']!r}\t{case.expected}\t{row['status']}")
    print(f"{len(inputs) - failures}/{len(inputs)} matched (seed {args.seed}, SymPy {s.__version__}, {failures} disagreements)")
    print("families: " + ", ".join(f"{family}={count}" for family, count in sorted(families.items())))
    return bool(failures or run.returncode)


if __name__ == "__main__":
    raise SystemExit(main())
