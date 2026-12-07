#!/usr/bin/env python3
"""Every production alert names the recipient it reaches.

WHY THIS EXISTS

An SNS topic with no subscription accepts every publish and delivers it nowhere,
and nothing in AWS reports that: the alarm fires, the topic takes the message,
and nobody hears it. A budget threshold or an anomaly monitor with no recipient
is the same silence one step earlier. The recipients stay out of this public
repository. Each account holds them as SSM parameters the owner writes once
(docs/operations.md, Alert recipients), and a plan fails while a parameter a
leaf names is missing. A parameter no leaf names fails nothing, so what the tree
must hold is that every production leaf names one. That is what this checks.

WHAT IT CHECKS

For every production environment directory, live/aws/<account>/<region>/production/:

  observability  In create mode, the default, the leaf names
                 paging_endpoint_parameter, so its critical and warning topics
                 page. In adopt mode the topics are shared-observability's, so
                 every shared-observability leaf must name it instead.
  cost           The leaf names alert_email_parameter or lists budget_alert_emails,
                 so the budget thresholds and the anomaly subscription reach
                 someone.

An input counts from the leaf or from its envcommon file, the leaf winning, as
terragrunt's merge resolves them. A parameter counts only as a string literal
starting with "/". The gate reads literals, so an input it cannot evaluate is
refused rather than trusted. Comments are blanked first, so a commented-out
input names nothing.

ANTI-VACUITY

It refuses to report a pass unless it read at least one production observability
leaf and one production cost leaf. A scan that stops seeing the tree fails rather
than passing over every violation.

Exit 0 = every production alert names its recipient. Exit 1 = otherwise.
`--self-test` proves each refusal and acceptance above on fixture trees, and that
a self-test over a wrong case fails.
"""

from __future__ import annotations

import contextlib
import io
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from _hcl import blank_comments, items

ROOT = Path(__file__).resolve().parent.parent
ENVCOMMON = "live/_envcommon/aws"
PRODUCTION_LEAF = re.compile(r"live/aws/[^/]+/[^/]+/production/(?P<component>[^/]+)/terragrunt\.hcl")
SHARED_OBSERVABILITY_LEAVES = "live/aws/*/*/*/shared-observability/terragrunt.hcl"

# A parameter name, written as the literal the leaf passes: "/a/b/c".
PARAMETER = re.compile(r'"/[^"\s]+"')
# A list holding at least one element.
NON_EMPTY_LIST = re.compile(r"\[\s*[^\]\s]")

PAGES = "its critical and warning topics page no one"
EMAILS = "its budget thresholds and anomaly alerts reach no one"


@dataclass(frozen=True)
class Input:
    value: str
    where: str  # "<file>:<line>" of the attribute


@dataclass(frozen=True)
class Inputs:
    values: dict[str, Input]
    where: str  # "<leaf>:<line>" of the leaf's inputs block, cited for an input it lacks


def git_files(root: Path, pattern: str) -> list[str]:
    return subprocess.run(["git", "-C", str(root), "ls-files", pattern],
                          capture_output=True, text=True, check=True, timeout=60).stdout.split()


def line(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def read_inputs(root: Path, rel: str) -> Inputs:
    """The top-level attributes of one terragrunt file's `inputs` block."""
    path = root / rel
    if not path.is_file():
        return Inputs({}, f"{rel}:1")
    text = blank_comments(path.read_text())
    for top in items(text):
        if top.kind == "attr" and top.name == "inputs" and top.value.startswith("{"):
            found = {it.name: Input(it.value, f"{rel}:{line(text, it.offset)}")
                     for it in items(top.value[1:-1], top.inner + 1) if it.kind == "attr"}
            return Inputs(found, f"{rel}:{line(text, top.offset)}")
    return Inputs({}, f"{rel}:1")


def merged_inputs(root: Path, leaf: str, component: str) -> Inputs:
    """The leaf's inputs over its envcommon file's, as terragrunt merges them."""
    common = read_inputs(root, f"{ENVCOMMON}/{component}.hcl")
    own = read_inputs(root, leaf)
    return Inputs({**common.values, **own.values}, own.where)


def parameter_finding(inputs: Inputs, name: str, consequence: str) -> str | None:
    inp = inputs.values.get(name)
    if inp is None:
        return f"{inputs.where}: names no {name}, so {consequence}."
    if not PARAMETER.fullmatch(inp.value.strip()):
        return (f"{inp.where}: {name} = {inp.value} is not an SSM parameter name this gate can "
                f"read, so as far as it can tell {consequence}. Name the parameter as a string "
                f"literal starting with /.")
    return None


def observability_findings(root: Path, leaf: str) -> list[str]:
    inputs = merged_inputs(root, leaf, "observability")
    mode = inputs.values.get("observability_mode")
    if mode is None or mode.value.strip() == '"create"':
        found = parameter_finding(inputs, "paging_endpoint_parameter", PAGES)
        return [found] if found else []
    if mode.value.strip() != '"adopt"':
        return [f"{mode.where}: observability_mode = {mode.value} is not a mode this gate can read, "
                f"so it cannot tell whose topics page. Write \"create\" or \"adopt\"."]
    shared = sorted(git_files(root, SHARED_OBSERVABILITY_LEAVES))
    if not shared:
        return [f"{mode.where}: adopt mode publishes to shared-observability's topics, and no "
                f"shared-observability leaf exists to name their paging parameter, so {PAGES}."]
    out = []
    for rel in shared:
        found = parameter_finding(merged_inputs(root, rel, "shared-observability"),
                                  "paging_endpoint_parameter",
                                  f"the central topics {leaf} adopts page no one")
        if found:
            out.append(found)
    return out


def cost_findings(root: Path, leaf: str) -> list[str]:
    inputs = merged_inputs(root, leaf, "cost")
    listed = inputs.values.get("budget_alert_emails")
    if listed is not None and NON_EMPTY_LIST.match(listed.value.strip()):
        return []
    found = parameter_finding(inputs, "alert_email_parameter", EMAILS)
    return [found] if found else []


def check(root: Path = ROOT, min_observability: int = 1, min_cost: int = 1) -> int:
    leaves = [(m.group("component"), rel)
              for rel in sorted(git_files(root, "live/aws/*/*/production/*/terragrunt.hcl"))
              if (m := PRODUCTION_LEAF.fullmatch(rel))]
    observability = [rel for component, rel in leaves if component == "observability"]
    cost = [rel for component, rel in leaves if component == "cost"]
    if len(observability) < min_observability or len(cost) < min_cost:
        print(f"✗ read {len(observability)} production observability leaf(s) and {len(cost)} "
              f"production cost leaf(s), below the {min_observability} and {min_cost} this tree "
              f"holds; refusing to report a pass over a scan that may have stopped seeing it.")
        return 1

    findings = [f for rel in observability for f in observability_findings(root, rel)]
    findings += [f for rel in cost for f in cost_findings(root, rel)]
    if findings:
        for f in findings:
            print(f)
        print(f"✗ {len(findings)} production alert(s) name no recipient. Each account holds its "
              f"recipients as SSM parameters (docs/operations.md, Alert recipients); the leaf "
              f"must name them, or the alert goes nowhere and nothing reports it.")
        return 1
    print(f"✓ {len(observability)} production observability leaf(s) page through a named "
          f"parameter, and {len(cost)} production cost leaf(s) name an alert recipient")
    return 0


# ---------------------------------------------------------------- self-test

PROD = "live/aws/workload-production/us-east-1/production"
STAGING = "live/aws/workload-staging/us-east-1/staging"
SHARED = "live/aws/shared-services/us-east-1/shared/shared-observability/terragrunt.hcl"
PAGER = 'paging_endpoint_parameter = "/eks-agent-platform/production/alerts/pager_url"'
EMAIL = 'alert_email_parameter = "/eks-agent-platform/production/alerts/email"'
ENVCOMMON_OBSERVABILITY = 'terraform {\n  source = "x"\n}\n\ninputs = {\n  team = "sre"\n}\n'
ENVCOMMON_COST = 'terraform {\n  source = "x"\n}\n\ninputs = {\n  team = "finops"\n}\n'


def leaf(*attributes: str) -> str:
    return ('include "root" {\n  path = find_in_parent_folders("root.hcl")\n}\n\ninputs = {\n'
            + "".join(f"  {a}\n" for a in attributes) + "}\n")


def tree(observability: tuple[str, ...] = (PAGER,), cost: tuple[str, ...] = (EMAIL,),
         extra: dict[str, str] | None = None,
         envcommon_observability: str = ENVCOMMON_OBSERVABILITY) -> dict[str, str]:
    return {
        f"{ENVCOMMON}/observability.hcl": envcommon_observability,
        f"{ENVCOMMON}/cost.hcl": ENVCOMMON_COST,
        f"{PROD}/observability/terragrunt.hcl": leaf(*observability),
        f"{PROD}/cost/terragrunt.hcl": leaf(*cost),
        **(extra or {}),
    }


ADOPT = 'observability_mode = "adopt"'
COMMON_PAGER = ENVCOMMON_OBSERVABILITY.replace('team = "sre"', 'team = "sre"\n  ' + PAGER)

# (name, files, status, text the output holds)
CASES: list[tuple[str, dict[str, str], int, str]] = [
    ("every production alert names its recipient", tree(), 0,
     "1 production observability leaf(s) page through a named parameter"),
    ("an observability leaf naming no paging parameter", tree(observability=("enable_dashboard = true",)), 1,
     f"{PROD}/observability/terragrunt.hcl:5: names no paging_endpoint_parameter"),
    ("a paging parameter left empty", tree(observability=('paging_endpoint_parameter = ""',)), 1,
     f"{PROD}/observability/terragrunt.hcl:6: paging_endpoint_parameter = \"\" is not an SSM parameter name"),
    ("a paging parameter named only in a comment", tree(observability=("# " + PAGER,)), 1,
     "names no paging_endpoint_parameter"),
    ("a paging parameter named by an expression",
     tree(observability=("paging_endpoint_parameter = local.pager",)), 1,
     "is not an SSM parameter name this gate can read"),
    ("a paging parameter the envcommon file names",
     tree(observability=("enable_dashboard = true",), envcommon_observability=COMMON_PAGER), 0,
     "page through a named parameter"),
    ("a leaf emptying the envcommon file's paging parameter",
     tree(observability=('paging_endpoint_parameter = ""',), envcommon_observability=COMMON_PAGER), 1,
     "is not an SSM parameter name"),
    ("a cost leaf naming no recipient", tree(cost=("monthly_budget_limit = 10",)), 1,
     f"{PROD}/cost/terragrunt.hcl:5: names no alert_email_parameter"),
    ("a cost leaf listing its recipients", tree(cost=('budget_alert_emails = ["finops@example.com"]',)), 0,
     "1 production cost leaf(s) name an alert recipient"),
    ("a cost leaf listing no one", tree(cost=("budget_alert_emails = []",)), 1,
     "names no alert_email_parameter"),
    ("an adopt-mode cluster whose shared topics page",
     tree(observability=(ADOPT,),
          extra={SHARED: leaf('paging_endpoint_parameter = "/eks-agent-platform/shared/alerts/pager_url"')}), 0,
     "page through a named parameter"),
    ("an adopt-mode cluster whose shared topics page no one",
     tree(observability=(ADOPT,), extra={SHARED: leaf("alert_email_endpoints = []")}), 1,
     f"{SHARED}:5: names no paging_endpoint_parameter, so the central topics"),
    ("an adopt-mode cluster with no shared-observability leaf", tree(observability=(ADOPT,)), 1,
     "no shared-observability leaf exists"),
    ("a mode the gate cannot read", tree(observability=("observability_mode = local.mode", PAGER)), 1,
     "is not a mode this gate can read"),
    ("a staging leaf, which this does not hold",
     tree(extra={f"{STAGING}/observability/terragrunt.hcl": leaf("enable_dashboard = true")}), 0,
     "page through a named parameter"),
    ("no production leaf at all", {f"{ENVCOMMON}/cost.hcl": ENVCOMMON_COST}, 1,
     "refusing to report a pass"),
]


def fixture(files: dict[str, str]) -> tempfile.TemporaryDirectory:
    tmp = tempfile.TemporaryDirectory(prefix="alert-recipients-self-test-")
    root = Path(tmp.name)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "init", "-q", str(root)], check=True, timeout=60)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True, timeout=60)
    return tmp


def run(fn, *args) -> tuple[int, str]:
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        status = fn(*args)
    return status, out.getvalue()


def self_test(cases: tuple = tuple(CASES), meta: bool = True) -> int:
    failures = []
    for name, files, want, says in cases:
        with fixture(files) as tmp:
            status, output = run(check, Path(tmp))
        if status != want or says not in output:
            failures.append(f"{name}: exit {status}, wanted {want} with {says!r}\n"
                            + "".join(f"      {text}\n" for text in output.splitlines()[-4:]))
    if meta:
        # A self-test over a case it gets wrong must fail, or it proves nothing.
        wrong = ((CASES[1][0], CASES[1][1], 0, "page through a named parameter"),)
        if run(self_test, wrong, False)[0] == 0:
            failures.append("a self-test whose case expects a leaf with no pager to pass did not fail")
    if failures:
        print("check-production-alert-recipients.py --self-test FAILED:")
        for f in failures:
            print("  - " + f)
        return 1
    print(f"check-production-alert-recipients.py --self-test: {len(cases)} case(s) behave as the "
          f"rules say, and a self-test over a wrong case fails.")
    return 0


def cli(args: list[str]) -> int:
    if not args:
        return check()
    if args == ["--self-test"]:
        return self_test()
    print("usage: check-production-alert-recipients.py [--self-test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
