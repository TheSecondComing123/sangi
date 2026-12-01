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


x = s.Symbol("x", real=True)
SUPERSCRIPTS = str.maketrans("⁻⁺⁰¹²³⁴⁵⁶⁷⁸⁹", "-+0123456789")


def read_math(source):
    """Read scalar arithmetic, x, square roots, and tuples/lists of those values."""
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
    parser.add_argument("--sangi", type=Path, default=Path(__file__).resolve().parents[1] / ".build/debug/Sangi")
    args = parser.parse_args()
    if args.count < 1:
        parser.error("--count must be positive")
    inputs = list(cases(args.count, random.Random(args.seed)))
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
            matches = verify(case, row)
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
