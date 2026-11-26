#!/opt/homebrew/bin/python3.14
"""Compare Sangi's numeric display with independently constructed SymPy results."""
import argparse
import math
from pathlib import Path
import random
import subprocess

import sympy as s


def cases(count, rng):
    x = s.Symbol("x", real=True)
    for i in range(count):
        a, b, c = (rng.randint(-20, 20) for _ in range(3))
        p, q = (rng.randint(1, 20) for _ in range(2))
        match i % 12:
            case 0:
                yield f"({a}+{b})*{c} - ({b})/{q}", (a + b) * c - s.Rational(b, q)
            case 1:
                yield f"({a or 1}/{q})^{p % 9 - 4}", s.Rational(a or 1, q) ** (p % 9 - 4)
            case 2:
                yield f"sqrt({p}*{q}) + cbrt({a})", s.sqrt(p * q) + s.real_root(a, 3)
            case 3:
                name, function = rng.choice([("sin", s.sin), ("cos", s.cos), ("tan", s.tan)])
                angle = s.Rational(2 * a + 1, 60) * s.pi
                yield f"{name}(({2 * a + 1})*pi/60)", function(angle)
            case 4:
                yield f"ln({p}/{q}) + exp({a}/10)", s.log(s.Rational(p, q)) + s.exp(s.Rational(a, 10))
            case 5:
                yield f"{p}! / {q}!", s.factorial(p) / s.factorial(q)
            case 6:
                yield f"gcd({a},{b},{c}) + lcm({a},{b})", s.gcd_list([a, b, c]) + s.ilcm(a, b)
            case 7:
                yield f"{a} mod {q}", a % q
            case 8:
                yield f"d/dx ({a}*x^{p % 5 + 1} + {b}*x + {c}) at x = {q}", s.diff(
                    a * x ** (p % 5 + 1) + b * x + c, x).subs(x, q)
            case 9:
                yield f"∫ {a % 4}..{p % 5 + 5} ({b}*x^{q % 4 + 1} + {c}*x)", s.integrate(
                    b * x ** (q % 4 + 1) + c * x, (x, a % 4, p % 5 + 5))
            case 10:
                expression = (x - a) * (x - b)
                source = f"(x-({a}))*(x-({b}))"
                if p % 2:
                    expression *= x - c
                    source += f"*(x-({c}))"
                yield f"solve {source}=0", s.solve(expression, x)
            case 11:
                yield f"solve x^2 + ({a})*x + ({b}) = 0", s.solve(x**2 + a * x + b, x)


def number(text):
    text = text.strip().replace("−", "-").replace("\u2009", "")
    if "¯" in text:
        prefix, digits = text.split("¯")
        sign = -1 if prefix.startswith("-") else 1
        return float(prefix) + sign * int(digits) / (10 ** len(prefix.split(".")[1]) * (10 ** len(digits) - 1))
    return float(text)


def equivalent(decimal, expected):
    close = lambda left, right: math.isclose(left, float(right), rel_tol=2e-8, abs_tol=2e-9)
    try:
        if isinstance(expected, list):
            if not expected:
                return not decimal
            _, roots = decimal.replace("≈", "=").split("=", 1)
            actual = sorted(number(root) for root in roots.split(","))
            return len(actual) == len(expected) and all(map(close, actual, sorted(expected)))
        return close(number(decimal), expected)
    except ValueError:
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=3000)
    parser.add_argument("--seed", type=int, default=7026)
    parser.add_argument("--sangi", type=Path, default=Path(__file__).resolve().parents[1] / ".build/debug/Sangi")
    args = parser.parse_args()
    inputs = list(cases(args.count, random.Random(args.seed)))
    evaluated = subprocess.run([args.sangi, "--eval"], input="".join(f"{source}\n" for source, _ in inputs),
                               text=True, encoding="utf-8", capture_output=True, check=True, timeout=180).stdout.splitlines()
    failures = 0
    for (source, expected), line in zip(inputs, evaluated, strict=True):
        returned, exact, decimal = line.split(" ⟶ ")
        if returned != source:
            raise ValueError(f"Unexpected evaluator response: {line}")
        if not equivalent(decimal, expected):
            failures += 1
            print(f"{source}\t{exact}\t{decimal}\t{expected}")
    print(f"{len(inputs) - failures}/{len(inputs)} matched (seed {args.seed}, {failures} disagreements)")
    return bool(failures)


if __name__ == "__main__":
    raise SystemExit(main())
