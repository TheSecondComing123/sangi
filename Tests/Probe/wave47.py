#!/usr/bin/env python3
"""Generate the Wave 47 corpus and check the opt-in JSON resolver against SymPy."""

import argparse
from collections import Counter
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
from itertools import product
import json
from pathlib import Path
import random
import re
import subprocess
import sys

import sympy as sp
from sympy.ntheory.modular import solve_congruence
from sympy.parsing.sympy_parser import (
    convert_xor, implicit_multiplication_application, parse_expr, rationalize, standard_transformations,
)

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
LETTERS = "a b c d e g h j k l m n p q r s t v w x y z α β λ m_1 x₂".split()
CONNECTORS = ("as", "in", "to", "into", "->", "→", ",")
FILLERS = ("", "what is ", "find ", "compute ", "express ", "write ", "show ", "convert ")
X = sp.Symbol("x", real=True)
K = sp.Symbol("k", integer=True)
TRANSFORMS = standard_transformations + (convert_xor, implicit_multiplication_application)
NAMES = dict(x=X, k=K, pi=sp.pi, e=sp.E, i=sp.I, inf=sp.oo, ln=sp.log, log=sp.log,
             exp=sp.exp, sqrt=sp.sqrt, sin=sp.sin, cos=sp.cos, tan=sp.tan, abs=sp.Abs, rad=sp.Integer(1))
POINTS = tuple(sp.Rational(n, d) for n, d in (
    (sign * random.Random(47 + n).randrange(7, 67), n)
    for sign, n in ((-1, 3), (1, 5), (-1, 7), (1, 11))
))


@dataclass(frozen=True)
class Case:
    family: str
    source: str
    value: object = None
    status: tuple = ()
    conditions: tuple = ()
    visible: bool = False
    required: tuple = ()
    forbidden: tuple = ()
    symbol: str = ""
    input_anchor: str = ""
    exact_form: str = ""
    fidelity: str = ""
    answer: str = ""
    copy: str = ""
    slot_prefix: str = ""
    message: str = ""


def registry():
    library = (ROOT / "Sources/Sangi/Library.swift").read_text()
    # The first three positional strings are signature, description and example.
    initializer = r'(?:\.init|\bSelf)\("([^"\n]+)",\s*"[^"\n]*",\s*"([^"\n]+)"'
    for signature, example in re.findall(initializer, library):
        name = signature.split()[0]
        yield name, example


def symbol_operand(example, symbol):
    # Exercise a symbolic position in an otherwise valid example. Leave a
    # radix literal intact, since its alphabet is data rather than math.
    if example.startswith(("hex(", "bin(", "oct(")):
        return f"{example}+sin({symbol})"
    if example.startswith("base("):
        return example.rsplit(",", 1)[0] + f", {symbol})"
    if example.startswith("plot "):
        return example.replace("sin(x)", f"sin(x+{symbol})", 1)
    match = re.search(r"(?<![\w.])x(?![\w.])", example)
    if match:
        return example[:match.start()] + symbol + example[match.end():]
    match = re.search(r"(?<![\w.])(?:\d+(?:\.\d+)?|\.\d+)(?!\w)", example)
    if match:
        return example[:match.start()] + symbol + example[match.end():]
    return f"{example}+sin({symbol})"


def corpus():
    for (name, example), symbol in product(registry(), LETTERS):
        source = symbol_operand(example, symbol)
        yield Case("symbols", source, symbol=symbol)
    words = (ROOT / "Sources/Sangi/Words.swift").read_text()
    for word, symbol in product(re.findall(r'\.init\(spelling: "([^"]+)"', words), LETTERS):
        expression = f"({symbol}^2-1)/({symbol}-1)"
        if word in ("solve", "rearrange"):
            expression = f"{symbol}*x+2=11 for x"
        elif word in ("combine logs", "expand logs", "split logs", "condense"):
            expression = f"ln({symbol})+ln(2)"
        elif word in ("reduce powers", "product to sum"):
            expression = f"cos({symbol})^2"
        yield Case("symbols", f"{word} {expression}", symbol=symbol)
    phrases = (
        "determinant of [{a},2;3,4]", "inverse of [{a},2;3,4]", "row reduce [{a},2;3,4]",
        "matrix rank [{a},2;3,4]", "null space [{a},2;3,4]", "kernel [{a},2;3,4]",
        "eigenvalues [{a},2;3,4]", "characteristic polynomial [{a},2;3,4]",
        "matrix trace [{a},2;3,4]", "conjugate transpose [{a},2;3,4]", "transpose [{a},2;3,4]",
        "magnitude of [{a},2]", "dot product of [{a},2] and [3,4]",
        "distance from ({a},0) to ({a},1)", "prime after {a}", "prime before {a}",
        "nth prime {a}", "factors of {a}", "integer square root of {a}", "is {a} prime?",
        "is {a} a perfect square?", "differentiate {a}^2 with respect to {a}",
        "derivative of {a}^2 with respect to {a}", "solve 2*{a}+1=3 for {a}",
        "isolate {a} in 2*{a}+1=3", "make {a} the subject of 2*{a}+1=3",
        "Σ {a}^2, {a}=1..4", "Π {a}^2, {a}=1..4",
    )
    for phrase, symbol in product(phrases, LETTERS):
        yield Case("symbols", phrase.format(a=symbol), symbol=symbol)
    for symbol in ("m", "s", "g", "h", "l", "d"):
        yield Case("symbols", f"abs(5 {symbol})", required=("quantity",))
    yield Case("symbols", "ln(e)", 1)
    yield Case("symbols", "sum(e^2,e=1..3)", 14)
    yield Case("symbols", "integral(e,e,0,1)", sp.Rational(1, 2))

    for start in range(5):
        for ratio in (sp.Rational(1, 2), sp.Rational(1, 3), sp.Rational(-2, 3), sp.Rational(-1, 2)):
            for end in (6, 12, sp.oo):
                exponent = "inf" if end == sp.oo else end
                yield Case("bounds", f"sum(({ratio})^k, k={start}..{exponent})",
                           sp.summation(ratio**K, (K, start, end)))
        yield Case("bounds", f"sum(k^2,k={start}..n)", conditions=("n ∈ ℤ",))
        yield Case("bounds", f"product(k+1,k={start}..n)", status=("symbolic-bound", "unsupported"))
        yield Case("bounds", f"product(2,k={start}..inf)", status=("divergent", "symbolic-bound", "unsupported"))
        yield Case("bounds", f"product(1,k={start}..inf)", status=("symbolic-bound", "unsupported"))
    for power in (2, 4, 6, 8):
        for start in (1, 2, 3):
            yield Case("bounds", f"sum(1/k^{power},k={start}..inf)", sp.summation(K**-power, (K, start, sp.oo)))
            yield Case("bounds", f"integral(1/x^{power},x,{start},inf)", sp.Rational(start)**(1-power)/(power-1))
    for power in range(1, 9):
        yield Case("bounds", f"limit((1+{power}/x)^x,x,inf)", sp.exp(power))
        yield Case("bounds", f"limit(x^{power},x,-inf)", (-1)**power * sp.oo)
        yield Case("bounds", f"integral(x^{power},x,0,1)", sp.Rational(1, power+1))
        yield Case("bounds", f"product(k,k=1..{power})", sp.factorial(power))
    for source, expected in (
        ("sum(1/k,k=1..inf)", ("divergent",)),
        ("sum(sin(k)/k,k=1..inf)", ("unsupported",)),
        ("integral(1/x,x,1,inf)", ("divergent",)),
        ("integral(exp(-x),x,0,inf)", 1),
        ("integral(x,x,0,n)", ("symbolic-bound", "unsupported")),
        ("limit(sin(x),x,inf)", ("limit-does-not-exist", "unsupported")),
        ("limit(1/x,x,0,left)", -sp.oo),
        ("limit(1/x,x,0,right)", sp.oo),
        ("limit(1/x,x,0)", ("limit-does-not-exist",)),
    ):
        yield Case("bounds", source, status=expected) if isinstance(expected, tuple) else Case("bounds", source, expected)

    for a in range(1, 13):
        for b in (2, 3, 5, 7, 11):
            if a == b:
                continue
            yield Case("simplification", f"sqrt({a+b}+2sqrt({a*b}))", sp.sqrt(a)+sp.sqrt(b))
            yield Case("simplification", f"rationalize(1/(sqrt({b})+{a}))", 1/(sp.sqrt(b)+a))
        yield Case("simplification", f"simplify(sin({a}*x)^2+cos({a}*x)^2)", 1)
        yield Case("simplification", f"simplify(exp(ln({a}+x)))", a+X)
        yield Case("simplification", f"simplify(tan({a}*x)*cos({a}*x))", sp.sin(a*X))
    for trig_name, denominator in product(("cos", "sin", "tan"), (3, 4, 5, 6, 8, 10, 12)):
        yield Case("simplification", f"{trig_name}(pi/{denominator})", getattr(sp, trig_name)(sp.pi/denominator),
                   fidelity="exact")

    radix = ("hex", "binary", "factored")
    for value in (-1, 0, 1, 2, 7, 16, 127, 2**64, 10**100+7):
        yield Case("forms", str(value), sp.Integer(value), forbidden=radix if abs(value) < 2 else (),
                   required=radix if abs(value) >= 2 else ())
    for value in range(-9, 10):
        for expression in ("sin(pi)+{n}", "e^(i*pi)+{n}+1", "(x-x)+{n}", "ln(1)+{n}"):
            yield Case("forms", expression.format(n=value), sp.Integer(value), forbidden=radix)
    for expr, expected in (("-0", 0), ("-0.0", 0), ("(1/2)*2", 1), ("(3/2)*2", 3), ("inf", sp.oo), ("-inf", -sp.oo)):
        yield Case("forms", expr, expected, forbidden=radix if expected != 3 else ())
    for source in ("NaN", "0/0", "inf-inf", "0*inf"):
        yield Case("forms", source, status=("invalid-input", "undefined"), forbidden=radix)

    for connector, filler, n in product(CONNECTORS, FILLERS, range(17, 20)):
        source = f"{filler}(({n}x^4+5x^3+6x^2)/(x^2-1))"
        joiner = ", " if connector == "," else f" {connector} "
        target = "long division" if connector != "," else "expanded"
        yield Case("connectors", source + joiner + target, input_anchor=str(n),
                   exact_form="long-division" if target == "long division" else "expanded")
    for filler, connector in product(FILLERS, CONNECTORS[:-1]):
        yield Case("connectors", f"{filler}((sqrt(144)+5/7)*3+7/9) ft {connector} cm",
                   input_anchor="144")
    for n in range(117, 130):
        for source in (
            f"solve ({n}x^3+5x^2-2x+7777)/(x^2+9x+20) = 11 for x",
            f"differentiate (({n}x^4+5x^3+6x^2)/(x^2-1)) with respect to x",
            f"distance from ({n}/13,(sqrt(144)+5/7)*3) to (17/13,sqrt(9+16))",
        ):
            yield Case("connectors", source, input_anchor=str(n))

    for n in range(1, 16):
        source = f"(x^2-{n*n})/(x-{n})"
        for expr in (source, f"simplify({source})", f"together({source})", f"cancel({source})"):
            yield Case("conditions", expr, X+n, conditions=(f"x ≠ {n}",), visible=True)
        yield Case("conditions", f"solve y={n}*m*x+2 for x", conditions=("≠ 0",), visible=True)
        yield Case("conditions", f"sum((x-k)/(x-k),k={n}..{n+2})", 3,
                   conditions=tuple(f"x ≠ {j}" for j in range(n, n+3)), visible=True)
        yield Case("conditions", f"product((x-k)/(x-k),k={n}..{n+2})", 1,
                   conditions=tuple(f"x ≠ {j}" for j in range(n, n+3)), visible=True)
    for source, condition, visible in (
        ("inv([a,b;c,d])", "≠ 0", True), ("[a,b;c,d]^-1", "≠ 0", True),
        ("1/(a*d-b*c)", "≠ 0", False), ("exp(ln(x))", "x ≠ 0", True),
        ("ln(x)-ln(x)", "x ≠ 0", True), ("ln(x)", "x ≠ 0", False),
    ):
        yield Case("conditions", source, conditions=(condition,), visible=visible)
    yield Case("conditions", "linsolve([a,b;c,d],[1,2])", status=("invalid-input", "unsupported"))
    yield Case("conditions", "integral(exp(-a*x),x,0,1)", status=("symbolic-bound", "unsupported"))

    for source in ("355/113", "sqrt(2)", "sqrt(19)", "(1+sqrt(5))/2", "pi"):
        yield Case("forms", f"{source} as cf", exact_form="continued-fraction")



def gallery_cases():
    for spelling, constant in (("e", sp.E), ("pi", sp.pi)):
        derivative = sp.sin(X) * constant**X
        for source, value in (
            (f"diff(sin(x)*{spelling}^x, x)", sp.diff(derivative, X)),
            (f"diff({spelling}^x,x)", sp.diff(constant**X, X)),
            (f"integral({spelling}*x,x,0,1)", constant/2),
            (f"limit({spelling}^x,x,1)", constant),
            (f"sum({spelling}^k,k=1..3)", sum(constant**i for i in (1, 2, 3))),
            (f"simplify({spelling}*x+{spelling}*x)", 2*constant*X),
            (f"factor(x^2-{spelling}^2)", X**2-constant**2),
            (f"expand((x+{spelling})^2)", (X+constant)**2),
            (f"expand sin(2*{spelling}*x)", sp.sin(2*constant*X)),
            (f"det([{spelling},x;1,2])", 2*constant-X),
        ):
            yield Case("gallery-symbolic", source, value, fidelity="exact")
        yield Case("gallery-symbolic", f"solve {spelling}*x+1=0 for x", fidelity="exact",
                   copy=f"x = -1/{spelling}")

    for source, value in (
        ("diff(sin(x)*exp(x), x)", sp.diff(sp.sin(X)*sp.exp(X), X)),
        ("diff(sin(x)*e^x, x, 2)", sp.diff(sp.sin(X)*sp.exp(X), X, 2)),
        ("diff((e*pi)^x,x)", sp.diff((sp.E*sp.pi)**X, X)),
        ("diff(exp(x)*e^x*pi^x,x)", sp.diff(sp.exp(X)*sp.E**X*sp.pi**X, X)),
        ("integral(exp(x),x,0,1)", sp.E-1),
        ("integral(e^x,x,0,1)", sp.E-1),
        ("simplify(exp(x)*e^x)", sp.exp(2*X)),
        ("x*ln(pi)", X*sp.log(sp.pi)),
        ("diff(ln(pi)*x,x)", sp.log(sp.pi)),
        ("diff(sin(e)*x,x)", sp.sin(sp.E)),
        ("simplify(sin(e)+cos(pi))", sp.sin(sp.E)-1),
        ("(x^2-pi^2) as factored", X**2-sp.pi**2),
        ("factor(x*e+x*pi)", X*(sp.E+sp.pi)),
    ):
        yield Case("gallery-symbolic", source, value, fidelity="exact")

    for source in ("taylor(exp(x),x,0,3)", "taylor(e^x,x,0,3)"):
        yield Case("gallery-symbolic", source, fidelity="exact", exact_form="series",
                   copy="1 + x + x^2/2 + x^3/6 + O(x^4)")
    yield Case("gallery-symbolic", "taylor(pi^x,x,0,3)", status=("unsupported",))
    yield Case("gallery-symbolic", "(x^2-pi^2) as factored", exact_form="factored",
               answer="(x + π)(x − π)", fidelity="exact")
    yield Case("gallery-symbolic", "[sin(pi)*x,ln(pi)*x;e^x,pi^x]",
               fidelity="exact", copy="[[0, ln(pi)*x], [e^x, pi^x]]")
    yield Case("gallery-symbolic", "transpose([e^x,exp(x);pi^x,pi*x])",
               fidelity="exact", copy="[[e^x, pi^x], [e^x, pi*x]]")
    yield Case("gallery-symbolic", "[sin(e),pi;e,e^pi]", fidelity="exact",
               copy="[[sin(e), pi], [e, e^pi]]")
    yield Case("gallery-symbolic", "sum(sin(e*k),k,1,2)", fidelity="rounded",
               slot_prefix="Evaluated numerically")
    yield Case("gallery-symbolic", "integral(pi^x,x,0,1)", fidelity="estimate",
               slot_prefix="estimated error")
    yield Case("gallery-symbolic", "diff(sin(x)*e^x,x,1,1)",
               slot_prefix="Evaluated numerically", fidelity="rounded",
               value=sp.E*(sp.cos(1)+sp.sin(1)))

    layouts = (
        lambda r, m: f"crt([{r};{m}])",
        lambda r, m: f"crt([{r}],[{m}])",
        lambda r, m: "crt([" + ";".join(f"{a},{b}" for a, b in zip(r.split(","), m.split(","))) + "])",
        lambda r, m: ", ".join(f"x ≡ {a} mod {b}" for a, b in zip(r.split(","), m.split(","))),
    )
    rng = random.Random(50)
    pairs = [([2, 3, 2], [3, 5, 7]), ([2, 5, 7], [6, 9, 7])]
    for _ in range(20):
        seed = rng.randrange(-500, 500)
        moduli = rng.sample(range(2, 30), 3)
        pairs.append(([seed % m - rng.randrange(0, 3)*m for m in moduli], moduli))
    for residues, moduli in pairs:
        residue, modulus = solve_congruence(*zip(residues, moduli), check=True)
        for layout in layouts:
            source = layout(",".join(map(str, residues)), ",".join(map(str, moduli)))
            yield Case("gallery-integers", source, exact_form="congruence", fidelity="exact",
                       answer=f"x ≡ {residue} (mod {modulus})")
    for source, answer, form in (
        ("crt([2;3])", "x ≡ 2 (mod 3)", "congruence"),
        ("crt([[2,3,2],[3,5,7]])", "x ≡ 23 (mod 105)", "congruence"),
        ("crt([2,6;5,9])", "x ≡ 14 (mod 18)", "congruence"),
        ("egcd(30,12)", "6 = 1·30 − 2·12", "bezout"),
        ("egcd([30,12])", "6 = 1·30 − 2·12", "bezout"),
        ("divisors([12])", "[1, 2, 3, 4, 6, 12]", "list"),
        ("phi([12])", "4", "exact"),
        ("powmod([2,10,17])", "4", "exact"),
        ("inv(3,11)", "4", "exact"),
        ("nCr([5,2])", "10", "exact"),
    ):
        yield Case("gallery-integers", source, exact_form=form, fidelity="exact", answer=answer)
    for source in ("crt([0,2;1,2])", "crt([0,1],[2,2])", "x ≡ 0 mod 2, x ≡ 1 mod 2"):
        yield Case("gallery-integers", source, status=("proved-empty",),
                   message="No solution · 0 mod 2 conflicts with 1 mod 2")
    for source in ("crt([2,3],undefined)", "crt([2,3],0/0)", "crt([2,3],[])",
                   "crt([2,3],[5])", "crt([2,3],[5,0])", "crt([0,2;1,2;2,0])",
                   "inv([3,11])", "phi([12,13])", "divisors([12,13])"):
        yield Case("gallery-integers", source, status=("invalid-input", "undefined"))

    for source, answer, form in (
        ("2026-12-25 - 2026-12-05", "20 days", "exact"),
        ("2026-12-25-2026-12-05", "20 days", "exact"),
        ("2026-12-05 - 2026-12-25", "−20 days", "exact"),
        ("2026-12-25 - 2026-12-05 as weeks and days", "2 weeks 6 days", "weeks-days"),
        ("2026-12-05 - 2026-12-25 as weeks + days", "−(2 weeks + 6 days)", "weeks-days"),
        ("2026-12-25 - 2026-12-05 in hours", "480 hours", "calendar-hours"),
        ("2026-12-25 - 2026-12-05 as latex", r"20\,\mathrm{days}", "latex"),
        ("2026-12-25 - 2026-12-05 as code", "datetime.timedelta(days=20)", "code"),
        ("2026-12-25 + 3 weeks", "Fri, Jan 15, 2027", "date"),
        ("date 2026-12-25 + 3 weeks", "Fri, Jan 15, 2027", "date"),
        ("date(2026-12-25) + 3 weeks", "Fri, Jan 15, 2027", "date"),
        ("date(2026,12,25) + 3.0 weeks", "Fri, Jan 15, 2027", "date"),
        ("weekday of 2026-12-25", "Friday", "weekday"),
        ("day of week 2026-12-25", "Friday", "weekday"),
        ("2026-12-25 as weekday", "Friday", "weekday"),
        ("weekday(2026-12-25)", "5", "exact"),
        ("day(2024-02-29)+month(2024-02-29)", "31", "exact"),
        ("days from 2026-12-25 to 2026-12-05", "20 days", "exact"),
        ("days(2026-12-05,2026-12-25)", "20 days", "exact"),
        ("2026-12-25T15:30Z - 2026-12-25T12:00Z", "3:30:00", "duration"),
        ("2026-12-25T15:30+01:00 - 2026-12-25T12:00:00Z", "2:30:00", "duration"),
        ("2026-12-25T15:30 - 2026-12-25T12:00", "3:30:00", "duration"),
        ("1970-01-01T00:01 to unix", "60", "epoch"),
        ("2026-12-5", "2009", "exact"),
        ("12026-12-25", "11989", "exact"),
    ):
        yield Case("gallery-dates", source, exact_form=form, fidelity="exact", answer=answer,
                   slot_prefix="Read as UTC" if source in (
                       "2026-12-25T15:30 - 2026-12-25T12:00", "1970-01-01T00:01 to unix") else "")

    today = datetime.now(timezone.utc).date()
    days = (datetime(2026, 12, 25).date() - today).days
    count = str(days).replace("-", "−")
    for source in ("days until 2026-12-25", "2026-12-25 - today"):
        yield Case("gallery-dates", source, exact_form="exact",
                   answer=f"{count} {'day' if abs(days) == 1 else 'days'}", slot_prefix=f"Today is {today}")
    for source in ("2024-02-30", "2026-12-25 + 0.5 weeks", "2026-12-25T15:60Z",
                   "2024-03-01T00:00-00:00", "2024-03-01T00:00+00:60"):
        yield Case("gallery-dates", source, status=("invalid-input",))

def compare_value(expected, copy, exact):
    text = copy.split("  (", 1)[0].removeprefix("≈ ").replace("−", "-")
    text = re.sub(r"(?<!\w)ln\|([^|]+)\|", r"ln(abs(\1))", text)
    # Only parse the scalar algebra vocabulary generated above. Never hand
    # arbitrary CLI text to SymPy's Python-based expression parser.
    names = set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", text))
    if not re.fullmatch(r"[A-Za-z0-9_.+*/^() |\-]+", text) or names - NAMES.keys():
        return None
    try:
        transforms = TRANSFORMS + (rationalize,) if exact else TRANSFORMS
        actual = parse_expr(text, local_dict=NAMES.copy(), transformations=transforms)
        if actual == expected:
            return True
        if actual in (sp.oo, -sp.oo) or expected in (sp.oo, -sp.oo):
            return False
        for point in POINTS:
            residual = actual.subs(X, point) - sp.sympify(expected).subs(X, point)
            if exact:
                if sp.simplify(residual) != 0:
                    return False
                continue
            estimate = residual.evalf(40)
            if not estimate.is_finite or not abs(complex(estimate)) <= 1e-7:
                return False
    except (ValueError, TypeError, SyntaxError, ArithmeticError, AttributeError):
        return None
    return True


def check(case, record):
    failures = []
    code = record["status"]["code"] or record["status"]["validity"]
    offered = set(record["rowForms"] + record["namedForms"])
    if case.status and code not in case.status:
        failures.append(("status", list(case.status), code))
    if case.exact_form and record["selectedForm"] != case.exact_form:
        failures.append(("selected", case.exact_form, record["selectedForm"]))
    if case.fidelity and record["displayFidelity"] != case.fidelity:
        failures.append(("fidelity", case.fidelity, record["displayFidelity"]))
    for field, expected in (("answer", case.answer), ("copy", case.copy), ("message", case.message)):
        observed = record["status"]["message"] if field == "message" else record[field]
        if expected and expected != observed:
            failures.append((field, expected, observed))
    if case.slot_prefix and not (record["slot"] or "").startswith(case.slot_prefix):
        failures.append(("slot", case.slot_prefix, record["slot"]))
    for form in case.required:
        if form not in offered and form != record["kind"]:
            failures.append(("required", form, sorted(offered)))
    for form in case.forbidden:
        if form in offered:
            failures.append(("forbidden", form, sorted(offered)))
    if case.symbol and case.symbol != "e":
        latex = record.get("typesetInput") or ""
        if record["kind"] == "quantity" or r"\mathrm{" + case.symbol + "}" in latex:
            failures.append(("symbol-as-unit", case.symbol, record["kind"]))
    if case.input_anchor:
        latex = record.get("typesetInput") or ""
        if case.input_anchor not in latex or r"\frac{" not in latex:
            failures.append(("typeset-input", case.input_anchor, latex))
    for condition in case.conditions:
        simple_pole = re.fullmatch(r"x ≠ (\d+)", condition)
        equivalent = f"x − {simple_pole[1]} ≠ 0" if simple_pole else condition
        if not any((condition in c["text"] or c["text"] == equivalent) and (not case.visible or c["vanished"])
                   for c in record["conditions"]):
            failures.append(("condition", condition, record["conditions"]))
    if case.visible and record["slot"] is None:
        failures.append(("slot", "visible condition", None))
    oracle = "not-applicable"
    if case.value is not None:
        if not record["copy"]:
            failures.append(("missing-value", str(case.value), code))
        else:
            agreement = compare_value(case.value, record["copy"], record["displayFidelity"] == "exact")
            if agreement is True:
                oracle = "match"
            elif agreement is None:
                oracle = "limitation"
                failures.append(("oracle-limit", str(case.value), record["copy"]))
            else:
                oracle = "mismatch"
                failures.append(("value", str(case.value), record["copy"]))
    return failures, oracle


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / ".build/debug/Sangi")
    parser.add_argument("--output", type=Path, default=ROOT / ".build/codex/wave-47-probe.jsonl")
    parser.add_argument("--triage", type=Path, default=HERE / "wave47-triage.json")
    parser.add_argument("--timeout", type=int, default=360)
    args = parser.parse_args()
    cases = list(dict.fromkeys([*corpus(), *gallery_cases()]))
    if len({case.source for case in cases}) < 1500:
        parser.error("the corpus must contain at least 1,500 distinct inputs")
    triage = json.loads(args.triage.read_text()) if args.triage.is_file() else {}
    run = subprocess.run([str(args.binary), "--eval", "--json", "-"], input="\n".join(c.source for c in cases) + "\n",
                         text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=args.timeout)
    if run.returncode not in (0, 1) or run.stderr:
        parser.error(f"calculator exited {run.returncode}: {run.stderr}")
    records = [json.loads(line) for line in run.stdout.splitlines()]
    if len(records) != len(cases):
        parser.error(f"expected {len(cases)} records, got {len(records)}")

    counts = Counter()
    fingerprint_counts = Counter()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("w") as output:
        for case, record in zip(cases, records, strict=True):
            if record["input"] != case.source:
                parser.error(f"out-of-order result for {case.source!r}")
            counts[case.family, "cases"] += 1
            findings, oracle = check(case, record)
            counts[case.family, f"oracle-{oracle}"] += 1
            for field, expected, actual in findings:
                key = hashlib.sha256(json.dumps([case.family, case.source, field, expected, actual],
                                                sort_keys=True).encode()).hexdigest()[:20]
                classification = triage.get(key, {})
                fingerprint_counts[key] += 1
                disposition = classification.get("classification", "untriaged")
                if disposition not in {"acceptable difference", "oracle limitation", "real bug"} or not classification.get("reason"):
                    disposition = "untriaged"
                counts[case.family, disposition] += 1
                print(json.dumps(dict(id=key, family=case.family, source=case.source, field=field,
                                      expected=expected, actual=actual, classification=disposition)), file=sys.stderr)
            print(json.dumps(dict(family=case.family, oracle=oracle, findingCount=len(findings), **record),
                             ensure_ascii=False), file=output)

    for family in sorted({case.family for case in cases}):
        group = {key: value for (name, key), value in counts.items() if name == family}
        print(f"{family}: {json.dumps(group, sort_keys=True)}")
    print(f"{len(cases)} records, {len({case.source for case in cases})} distinct inputs")
    stale = triage.keys() - fingerprint_counts.keys()
    if stale:
        print(f"{len(stale)} stale triage entries", file=sys.stderr)
    return int(bool(stale or any(key == "untriaged" for _, key in counts)))


if __name__ == "__main__":
    raise SystemExit(main())
