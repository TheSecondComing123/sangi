#!/usr/bin/env python3
"""Audit stdlib spec entries against resolver/CLI contracts and offscreen copy checks."""
import argparse
from collections import defaultdict
from dataclasses import dataclass
import json
from pathlib import Path
import re
import sys
from typing import Optional

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "Tests"
SPEC = ROOT / "docs/stdlib/spec.md"
ADDITIONAL_ENTRIES = {
    "v1.1": {"2.5 isqrt / issquare (A15)", "2.9 matrix power (ordinary)", "2.10 cov / pcov (A17)"},
    "v1.2": {"2.7 domain (A14)", "2.8 checked quadrature and exact erf (A14)",
             "2.9 certified eigenvalues (A14)", "A4 terminable worker"},
}
UI_CHECKS = {
    "2.12 Grammar": [("stdlib-connectors", "filler")],
    "2.12 Completion": [("stdlib-connectors", "suggestionDetails"), ("stdlib-matrix", "suggestions")],
    "2.12 Help (⌘?)": [("stdlib-help", "helpForms"), ("stdlib-help", "helpKeys")],
}
V12_UI_CHECKS = {
    "2.12 Help (⌘?)": [("stdlib-help-v12", "helpPage", "library"),
                       ("stdlib-help-v12", "helpRows", ["charpoly(matrix, variable)"]),
                       ("stdlib-help-v12", "helpRows", []),
                       ("stdlib-help-v12", "helpLibraryAnswer", "λ² − 5λ − 2"),
                       ("stdlib-help-v12", "focusedSurface", "input")],
    "A4 terminable worker": [("stdlib-worker", "pendingForm", "Factored"),
                            ("stdlib-worker", "workerChildren", 1),
                            ("stdlib-worker", "workerChildren", 0),
                            ("stdlib-worker", "workerReaped", True),
                            ("stdlib-worker", "status", "Stopped")],
}
FORM_LABELS = {"latex": "LaTeX", "rref": "RREF", "bezout": "Bézout", "boolean": "true/false",
               "dms": "DMS", "iso-date": "ISO date", "utc": "UTC", "duration": "h:mm:ss",
               "augmented-rref": "Augmented RREF", "expanded-trig": "Trig expanded",
               "vertex": "Vertex form", "horner": "Horner form", "power-reduced": "Power-reduced"}
RESULT_FIELDS = {"kind", "selectedForm", "rowForms", "answer", "copy", "retainedFidelity",
                 "displayFidelity", "conditions", "status"}
STATUS_FIELDS = {"validity", "request", "coverage", "code"}


@dataclass(frozen=True)
class CopyCheck:
    scenario: str
    row_step: int
    copy_step: int
    checked: int
    form: Optional[str]
    degrees: bool


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def spec_entries(path, tier):
    """Section 2.12 has a column per release. Earlier tables put the tier last."""
    entries = set(ADDITIONAL_ENTRIES[tier])
    section = None
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("### 2."):
            section = line.split()[1]
        elif line.startswith("## 3."):
            break
        elif line.startswith("|") and section is not None:
            cells = [cell.strip() for cell in re.split(r"(?<!\\)\|", line)[1:-1]]
            if section == "2.12":
                column = 1 if tier == "v1.1" else 2
                if len(cells) == 3 and cells[0] not in {"item", "---"} and cells[column]:
                    entries.add(f"{section} {cells[0]}")
            elif tier in cells[-1] and (tier != "v1.1" or cells[-1].startswith(tier)):
                entries.add(f"{section} {cells[0]}")
    return entries


def source_key(source):
    # Allow fixture formatting around explicit separators, but preserve adjacency
    # that distinguishes a repetend from multiplication.
    parts = re.split(r"""("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')""", source.strip())
    return "".join(part if index % 2 else re.sub(r"\s*([,;=])\s*", r"\1", part)
                   for index, part in enumerate(parts))


def e2e_checks():
    copies = defaultdict(list)
    ui = defaultdict(list)
    for path in sorted((TESTS / "E2E").glob("*.json")):
        source = row_step = view_step = form = copy_step = None
        degrees = False
        clipboard = None
        for index, step in enumerate(read_json(path), 1):
            operation, value = next(iter(step.items()))
            if operation in {"paste", "type"}:
                source = value
                row_step = view_step = form = copy_step = None
                if operation == "paste":
                    clipboard = value
            elif operation == "key" and value == "cmd-c":
                copy_step = index
            elif operation in {"keys", "chooseMore"} or operation == "key" and value in {"tab", "shift-tab"}:
                view_step = form = copy_step = None
            elif operation == "setting":
                degrees = value.get("degrees", degrees)
                if set(value) != {"textSize"}:
                    row_step = view_step = form = copy_step = None
            elif operation not in {"expect", "snap", "wait", "key"} or operation == "key" and value not in {"cmd-?"}:
                source = row_step = view_step = form = copy_step = None

            expect = value if operation == "expect" else {}
            if operation == "snap" and isinstance(value, dict):
                expect = value.get("expect", {})
            for key, expected in expect.items():
                ui[path.stem, key].append((index, expected))
            if "input" in expect and expect["input"] != source:
                source = expect["input"]
                row_step = view_step = form = copy_step = None
            if "forms" in expect or "formsAX" in expect:
                row_step = index
            if "answer" in expect or "form" in expect:
                view_step = index
                form = expect.get("form", form)
            if (source and row_step and view_step and copy_step and max(row_step, view_step) < copy_step
                    and isinstance(expect.get("clipboard"), str)
                    and expect.get("copied") is not False
                    and (expect["clipboard"] != clipboard or expect.get("clipboardPayload") is True
                         or expect.get("copied") is True)):
                check = CopyCheck(path.stem, row_step, copy_step, index, form, degrees)
                copies[source_key(source), expect["clipboard"]].append(check)
                copy_step = None
            if "clipboard" in expect:
                clipboard = expect["clipboard"]
    return copies, ui


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--missing", action="store_true", help="print gaps only")
    parser.add_argument("--v12", action="store_true", help="audit v1.2 additions")
    args = parser.parse_args()
    tier = "v1.2" if args.v12 else "v1.1"
    manifest = read_json(TESTS / ("stdlib-coverage-v12.json" if args.v12 else "stdlib-coverage.json"))
    ui_checks = V12_UI_CHECKS if args.v12 else UI_CHECKS
    failures = []
    if SPEC.exists():
        entries = spec_entries(SPEC, tier)
        failures.extend(f"spec entry missing from audit: {name}" for name in sorted(entries - manifest.keys()))
        failures.extend(f"audit entry missing from spec: {name}" for name in sorted(manifest.keys() - entries))

    contracts = {}
    for path in sorted((TESTS / "Contracts").glob("*.json")):
        for row in read_json(path):
            key = f"{path.stem}/{row['id']}"
            if key in contracts:
                failures.append(f"duplicate contract ID: {key}")
            contracts[key] = row

    copies, ui = e2e_checks()
    count = 0
    for entry, ids in manifest.items():
        if not ids and not (args.v12 and entry in ui_checks):
            failures.append(f"{entry}: no contract IDs")
        if not args.missing:
            print(entry)
        for contract_id in ids:
            row = contracts.get(contract_id)
            if row is None:
                failures.append(f"{entry}: missing contract {contract_id}")
                continue
            expected = row["expected"]
            if (not RESULT_FIELDS <= expected.keys() or not isinstance(expected.get("copy"), str)
                    or not STATUS_FIELDS <= expected.get("status", {}).keys()):
                failures.append(f"{entry}: incomplete result contract {contract_id}")
                continue
            matches = copies[source_key(row["source"]), expected["copy"]]
            request = row["request"]
            if "degrees" in request:
                matches = [hit for hit in matches if hit.degrees == request["degrees"]]
            if selected := expected["selectedForm"]:
                label = FORM_LABELS.get(selected, selected.replace("-", " ").capitalize())
                # Older checks without a selected chip still assert answer, row and copy.
                matches = [hit for hit in matches if hit.form == label
                           or selected == "base" and (hit.form or "").startswith("Base ")
                           or selected == "binary-width" and re.fullmatch(r"Binary \([0-9]+-bit\)", hit.form or "")
                           or selected == "duration-unit" and hit.form == expected["answer"].rsplit(" ", 1)[-1]
                           or hit.form is None and not request.get("form")]
            if not matches:
                failures.append(f"{entry}: no row and copy assertion for {contract_id} ({row['source']})")
            elif not args.missing:
                steps = ", ".join(f"{hit.scenario} row {hit.row_step}, copy {hit.copy_step}–{hit.checked}"
                                  for hit in matches)
                print(f"  {contract_id}: {steps}")
            count += 1
        for name, key, *value in ui_checks.get(entry, []):
            steps = [index for index, actual in ui[name, key] if not value or [actual] == value]
            if not steps:
                evidence = f"={value[0]!r}" if value else ""
                failures.append(f"{entry}: {name} is missing its {key}{evidence} assertion")
            elif not args.missing:
                print(f"  {name} {key}: steps {', '.join(map(str, steps))}")
    for failure in failures:
        print(failure, file=sys.stderr)
    if not failures:
        print(f"{len(manifest)} {tier} entries covered by {count} contract links and offscreen checks")
    return bool(failures)


if __name__ == "__main__":
    raise SystemExit(main())
