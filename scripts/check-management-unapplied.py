#!/usr/bin/env python3
"""No workflow names the management account or an org environment.

WHY THIS EXISTS

The management account's leaves are applied by hand from the owner's private
management repository (live/aws/management/README.md). The tree here is their
reference wiring, with every value that names the estate left empty, so a plan
or apply of it from a workflow would plan against the real organization with
none of those values: removing SCP attachments, account assignments and member
accounts. `task` refuses the tree, and no workflow takes it today. This keeps it
so: a workflow change that would reach it fails here, before it can run.

WHAT IT CHECKS

Every string a workflow under .github/workflows/ carries (a run script, a
`with:` or `env:` value, a matrix entry, a dispatch input's option), as YAML
parses it, so a YAML comment is not one. No such string may:

  - be exactly `management` or `org`, as an account or environment value would;
  - name the management tree (live/aws/management), or a /management or /org
    path segment, after any region expression (us-east-1, ${REGION},
    ${{ inputs.region }}, *);
  - compare a value to `org` or `management` with = or == (a jq or shell filter
    such as drift.yml's `.env == "org"`, or an assignment such as
    ENVIRONMENT=org). != is an exclusion and passes.
  - select `org` or `management` positively, as a quoted list element
    (IN("staging", "org"), any(. == "x"; "org")) or a regex alternative
    (test("staging|org")).

What it does not catch: a glob or an expression that would reach those trees
without naming them, such as a discovery over live/aws/*/*/* with no
environment filter. deploy.yml and destroy.yml refuse any account but
workload-<environment> in their own steps, and drift.yml plans the environments
its filter names.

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
RULES = (
    (re.compile(r"live/aws/management(?![\w-])"), "names the management account's tree"),
    (re.compile(r"/(?:management|org)(?=[/\"'\s;)}]|$)"), "names a management or org path segment"),
    (re.compile(r"""(?<![!<>=])==?\s*["']?(?:org|management)["']?(?![\w-])"""),
     "compares a value to org or management, as a leaf filter or an assignment would"),
    (re.compile(r"""(?<!!=)(?<!!= )(?<![=\w-])["'](?:org|management)["'](?=\s*[,)\]])"""),
     "selects org or management from a list, as IN(...) or any(...) would"),
    (re.compile(r"""(?<=[|(])(?:org|management)(?=[|)"'])|(?<=["'(])(?:org|management)(?=\|)"""),
     "selects org or management in a regex alternation, as test(...) would"),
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
            at = where.lstrip(".")
            if text.strip() in REFUSED_VALUES:
                findings.append(f"{rel}: {at} is {text.strip()!r}, {REFUSED_VALUES[text.strip()]}.")
                continue
            for pattern, what in RULES:
                found = pattern.search(text)
                if found:
                    findings.append(f"{rel}: {at} {what}: {found.group(0)!r}.")
        options_seen += sum(1 for _ in dispatch_options(doc))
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
      - run: jq '.[] | select(.env != "org")' leaves.json
"""

CASES: list[tuple[str, dict[str, str], int, str]] = [
    ("workflows that name neither pass", {"deploy.yml": DEPLOY}, 0, "none of 1 workflow(s)"),
    ("a run script on the management tree fails",
     {"deploy.yml": DEPLOY.replace('"live/aws/${ACCOUNT}', '"live/aws/management')}, 1,
     "names the management account's tree"),
    ("a run script on an org environment directory fails",
     {"deploy.yml": DEPLOY.replace("${REGION}/${TARGET_ENV}", "us-east-1/org")}, 1,
     "names a management or org path segment"),
    ("an org environment option fails",
     {"deploy.yml": DEPLOY.replace("production]", "production, org]")}, 1,
     "is 'org', the org environment"),
    ("drift's filter widened to org fails",
     {"deploy.yml": DEPLOY.replace('.env != "org"', '.env == "org"')}, 1, "compares a value to org"),
    ("a quoted org in an IN list fails",
     {"deploy.yml": DEPLOY.replace('.env != "org"', '.env | IN("production", "staging", "org")')}, 1,
     "selects org or management from a list"),
    ("org in a regex alternation fails",
     {"deploy.yml": DEPLOY.replace('select(.env != "org")', 'select(.env | test("^(staging|production|org)$"))')}, 1,
     "selects org or management in a regex alternation"),
    ("an env value of management fails",
     {"deploy.yml": DEPLOY.replace("jobs:\n  plan:\n", "jobs:\n  plan:\n    env:\n      ACCOUNT: management\n")}, 1,
     "is 'management', the management account"),
    ("an org path after an inputs expression fails",
     {"deploy.yml": DEPLOY.replace("${REGION}/${TARGET_ENV}", "${{ inputs.region }}/org")}, 1,
     "names a management or org path segment"),
    ("a management matrix value fails",
     {"deploy.yml": DEPLOY, "drift.yml": "on: push\njobs:\n  plan:\n    strategy:\n      matrix:\n"
      "        account: [workload-staging, management]\n    steps:\n      - run: 'true'\n"}, 1,
     "is 'management', the management account"),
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
