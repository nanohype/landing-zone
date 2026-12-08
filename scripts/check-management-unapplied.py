#!/usr/bin/env python3
"""No workflow plans or applies the management account's leaves.

WHY THIS EXISTS

The management account's leaves are applied by hand from the owner's private
management repository (live/aws/management/README.md). The tree here is their
reference wiring, with every value that names the estate left empty, so a plan
or apply of it from a workflow would plan against the real organization with
none of those values: removing SCP attachments, account assignments and member
accounts. `task` refuses the tree, and no workflow takes it today. This keeps it
so: a workflow change that would reach it fails here, before it can run.

WHAT IT CHECKS

Every workflow under .github/workflows/:

  - names neither the management tree (live/aws/management) nor an org
    environment directory (<region>/org/) in any string it carries: a run
    script, a `with:` or `env:` value, a matrix entry. YAML comments are not
    strings, so a comment about the tree is not a finding.
  - offers neither `management` nor `org` as a workflow_dispatch input option,
    and lists neither as a matrix value, since either becomes a path segment of
    the leaf a job runs in.

A workflow whose leaves come from a glob or an input is held by the input's
options and the job's own account check (deploy.yml and destroy.yml accept only
workload-<environment>); this gate reads what a workflow names, not what a glob
would match.

ANTI-VACUITY

It refuses to report a pass unless it read at least one workflow, and at least
one workflow_dispatch input with options: a scan that stops seeing them fails
rather than passing.

Exit 0 = no workflow reaches the management account's leaves. Exit 1 = otherwise.
`--self-test` proves each refusal and acceptance above on fixture trees, and that
a self-test over a wrong case fails.
"""

from __future__ import annotations

import contextlib
import io
import re
import sys
import tempfile
from pathlib import Path
from typing import Any, Callable, Iterator

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ".github/workflows"
PATHS = (
    (re.compile(r"live/aws/management(?![\w-])"), "names the management account's tree"),
    (re.compile(r"(?<![\w-])us-[a-z]+-\d/org(?![\w-])|/\*/org/|(?<![\w-])\$\{?REGION\}?/org(?![\w-])"),
     "names an org environment directory"),
)
REFUSED_VALUES = {"management": "the management account", "org": "the org environment"}


def strings(node: Any, where: str) -> Iterator[tuple[str, str]]:
    """Every string scalar in a parsed workflow, with the key path it sits under."""
    if isinstance(node, str):
        yield where, node
    elif isinstance(node, dict):
        for key, value in node.items():
            yield from strings(value, f"{where}.{key}")
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from strings(value, f"{where}[{i}]")


def dispatch_options(doc: dict[Any, Any]) -> Iterator[tuple[str, list[Any]]]:
    on = doc.get("on", doc.get(True)) or {}
    dispatch = on.get("workflow_dispatch") if isinstance(on, dict) else None
    inputs = (dispatch or {}).get("inputs") or {}
    for name, spec in inputs.items():
        if isinstance(spec, dict) and isinstance(spec.get("options"), list):
            yield name, spec["options"]


def matrix_values(doc: dict[Any, Any]) -> Iterator[tuple[str, Any]]:
    for job, spec in (doc.get("jobs") or {}).items():
        matrix = ((spec or {}).get("strategy") or {}).get("matrix")
        if isinstance(matrix, dict):
            for key, values in matrix.items():
                for value in values if isinstance(values, list) else [values]:
                    yield f"jobs.{job}.strategy.matrix.{key}", value


def check(root: Path = ROOT) -> int:
    files = sorted([*(root / WORKFLOWS).glob("*.yml"), *(root / WORKFLOWS).glob("*.yaml")])
    if not files:
        print(f"✗ read no workflow under {WORKFLOWS}; refusing to report a pass over a scan that "
              f"may have stopped seeing them.")
        return 1
    findings: list[str] = []
    options_seen = 0
    for path in files:
        rel = path.relative_to(root).as_posix()
        doc = yaml.safe_load(path.read_text()) or {}
        for where, text in strings(doc, ""):
            for pattern, what in PATHS:
                found = pattern.search(text)
                if found:
                    findings.append(f"{rel}: {where.lstrip('.')} {what}: {found.group(0)!r}.")
        for name, options in dispatch_options(doc):
            options_seen += 1
            for value in options:
                if str(value) in REFUSED_VALUES:
                    findings.append(f"{rel}: the {name} input offers {value!r}, {REFUSED_VALUES[str(value)]}.")
        for where, value in matrix_values(doc):
            if str(value) in REFUSED_VALUES:
                findings.append(f"{rel}: {where} lists {value!r}, {REFUSED_VALUES[str(value)]}.")
    if options_seen == 0:
        print("✗ read no workflow_dispatch input with options; refusing to report a pass over a scan "
              "that may have stopped seeing deploy.yml's environment choice.")
        return 1
    if findings:
        for f in findings:
            print(f)
        print(f"✗ {len(findings)} workflow reference(s) reach the management account's leaves. They "
              f"are applied by hand from the owner's management repository "
              f"(live/aws/management/README.md); the tree here is reference wiring.")
        return 1
    print(f"✓ none of {len(files)} workflow(s) names the management tree or an org environment")
    return 0


# ---------------------------------------------------------------- self-test

DEPLOY = """name: deploy
on:
  workflow_dispatch:
    inputs:
      environment:
        type: choice
        options: [development, staging, production]
jobs:
  plan:
    runs-on: ubuntu-latest
    steps:
      # The management account's leaves (live/aws/management) are applied by hand.
      - run: cd "live/aws/${ACCOUNT}/${REGION}/${TARGET_ENV}/${COMPONENT}" && terragrunt plan
      - run: echo "gh secret delete NAME --org <org>; management stays local"
"""

CASES: list[tuple[str, dict[str, str], int, str]] = [
    ("workflows that name neither pass", {"deploy.yml": DEPLOY}, 0, "none of 1 workflow(s)"),
    ("a run script on the management tree fails",
     {"deploy.yml": DEPLOY.replace('"live/aws/${ACCOUNT}', '"live/aws/management')}, 1,
     "names the management account's tree"),
    ("a run script on an org environment directory fails",
     {"deploy.yml": DEPLOY.replace("${REGION}/${TARGET_ENV}", "us-east-1/org")}, 1,
     "names an org environment directory"),
    ("an org environment option fails",
     {"deploy.yml": DEPLOY.replace("production]", "production, org]")}, 1,
     "the environment input offers 'org'"),
    ("a management matrix value fails",
     {"deploy.yml": DEPLOY, "drift.yml": "on: push\njobs:\n  plan:\n    strategy:\n      matrix:\n"
      "        account: [workload-staging, management]\n    steps:\n      - run: 'true'\n"}, 1,
     "lists 'management', the management account"),
    ("no workflow refuses", {}, 1, "read no workflow"),
    ("no dispatch options refuses", {"ci.yml": "on: push\njobs: {}\n"}, 1, "read no workflow_dispatch input"),
]


def fixture(files: dict[str, str]) -> tempfile.TemporaryDirectory[str]:
    tmp = tempfile.TemporaryDirectory(prefix="management-unapplied-self-test-")
    root = Path(tmp.name)
    (root / WORKFLOWS).mkdir(parents=True)
    for name, text in files.items():
        (root / WORKFLOWS / name).write_text(text)
    return tmp


def run(fn: Callable[..., int], *args: object) -> tuple[int, str]:
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        status = fn(*args)
    return status, out.getvalue()


def self_test(cases: tuple[tuple[str, dict[str, str], int, str], ...] = tuple(CASES),
              meta: bool = True) -> int:
    failures = []
    for name, files, want, says in cases:
        with fixture(files) as tmp:
            status, output = run(check, Path(tmp))
        if status != want or says not in output:
            failures.append(f"{name}: exit {status}, wanted {want} with {says!r}\n"
                            + "".join(f"      {text}\n" for text in output.splitlines()[-4:]))
    if meta:
        # A self-test over a case it gets wrong must fail, or it proves nothing.
        wrong = ((CASES[1][0], CASES[1][1], 0, "none of 1 workflow(s)"),)
        if run(self_test, wrong, False)[0] == 0:
            failures.append("a self-test whose case expects a plan of the management tree to pass "
                            "did not fail")
    if failures:
        print("check-management-unapplied.py --self-test FAILED:")
        for f in failures:
            print("  - " + f)
        return 1
    print(f"check-management-unapplied.py --self-test: {len(cases)} case(s) behave as the rules "
          f"say, and a self-test over a wrong case fails.")
    return 0


def cli(args: list[str]) -> int:
    if not args:
        return check()
    if args == ["--self-test"]:
        return self_test()
    print("usage: check-management-unapplied.py [--self-test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
