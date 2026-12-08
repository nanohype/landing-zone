#!/usr/bin/env python3
"""Each deploy document applies a workload component after everything its leaves depend on.

docs/operations.md lists one environment's deploy order, a numbered component per
line, each saying what it depends on or that it is standalone. docs/first-deploy-aws.md
applies a first environment command by command. Both drifted from the leaves: each put
cluster-bootstrap ahead of the cluster-addons, dns and managed-monitoring leaves it
reads, so following either failed cluster-bootstrap's plan, and the guide listed dns as
an optional add-on. Nothing that runs a plan checks prose, so this does.

WHAT IT CHECKS

A component's dependencies are the last path element of each `dependency` block's
config_path and each `dependencies` path in its leaves under live/aws/workload-*/, its
own and those of the envcommon file it includes, in any workload environment.

docs/operations.md, the numbered list under "### Per Environment":

  - each entry reads `N. <component> (depends on A + B; note)` or
    `N. <component> (standalone; note)`, and they are numbered 1, 2, 3, ...;
  - each component comes after every component it depends on;
  - "depends on" names exactly the components it depends on, and a "standalone"
    component depends on none;
  - every component with a workload leaf is listed once and has a leaf in every
    workload environment, apart from EXEMPT, which carries each one's reason.

docs/first-deploy-aws.md, every `task apply ... COMPONENT=<c>` inside a fenced code
block:

  - the component has a workload leaf, and every component it depends on is applied
    on an earlier line.

It refuses to report a pass over fewer than 15 listed components, 45 workload leaves or
5 applies in the guide: any of those means the scan stopped seeing the tree.

Exit 0 = both documents hold to the leaves. Exit 1 = one does not, a file could not be
read, or the scan saw too little. Exit 2 = usage, or git does not track the tree.
"""

from __future__ import annotations

import contextlib
import io
import re
import subprocess
import sys
import tempfile
from pathlib import Path, PurePosixPath

from _hcl import blank_comments
from _repo import repo_is_visible

ROOT = Path(__file__).resolve().parent.parent
ORDER_DOC = "docs/operations.md"
GUIDE_DOC = "docs/first-deploy-aws.md"
ORDER_HEADING = "### Per Environment"

# Components with workload leaves that the per-environment order leaves out, each with
# the reason. docs/operations.md gives the same reasons in the list that follows the
# order, and explains github-oidc and fleet-hub at length further down.
EXEMPT: dict[str, str] = {
    "github-oidc": "applied once per account, locally, with the account's own admin "
                   "credentials, from its one development leaf",
    "ecr-public-pull": "applied after github-oidc, whose roles it reads, from its one "
                       "development leaf",
    "fleet-hub": "a stand-in for the hub account, applied in one workload account at a "
                 "time against the cluster that environment runs",
}

# The tree lists 20 components, has 65 workload leaves, and the guide applies 13.
# Fewer than these floors means the scan, not the tree, changed.
MIN_STEPS = 15
MIN_LEAVES = 45
MIN_APPLIES = 5

LEAF = re.compile(r"^live/aws/(workload-[^/]+)/[^/]+/([^/]+)/([^/]+)/terragrunt\.hcl$")
ENVCOMMON = re.compile(r"_envcommon/aws/([\w-]+)\.hcl")
ASSIGNMENT = re.compile(r"\b(config_path|paths)\s*=\s*")
ENTRY = re.compile(r"^(\d+)\.\s+([a-z0-9][a-z0-9-]*)(?:\s+\((.*)\))?\s*$")
# A value before the command may be a <placeholder> or a quoted string with spaces in it.
# Each kind of value starts with its own character, so a line splits into assignments in
# one way only: were a bare value allowed to start with a quote, `A="" A="" ...` could
# split exponentially many ways before failing.
APPLY = re.compile(r"^\s*(?:[A-Za-z_][A-Za-z0-9_]*=(?:<[^>\n]*>|\"[^\"\n]*\"|'[^'\n]*'|[^\s<\"'][^\s]*)\s+)*"
                   r"task apply\b.*\bCOMPONENT=([a-z0-9][a-z0-9-]*)")


def tracked(root: Path, *patterns: str) -> list[str]:
    return subprocess.run(
        ["git", "-C", str(root), "ls-files", *patterns],
        capture_output=True, text=True, check=True, timeout=60,
    ).stdout.split()


def string_at(text: str, i: int) -> tuple[str, int] | None:
    """The quoted HCL string that starts at text[i], and the index past it, or None.

    A `${...}` interpolation inside the string may hold quotes of its own."""
    if i >= len(text) or text[i] != '"':
        return None
    depth, j = 0, i + 1
    while j < len(text):
        c = text[j]
        if c == "\\":
            j += 2
            continue
        if text.startswith("${", j):
            depth += 1
            j += 2
            continue
        if depth and c == "}":
            depth -= 1
        elif not depth and c == '"':
            return text[i + 1:j], j + 1
        elif not depth and c == "\n":
            return None
        j += 1
    return None


def dependency_paths(text: str) -> tuple[list[str], list[str]]:
    """(the paths every config_path and dependencies path names, the values that are not
    quoted strings), comments ignored."""
    clean = blank_comments(text)
    found: list[str] = []
    unreadable: list[str] = []
    for m in ASSIGNMENT.finditer(clean):
        at = m.end()
        if m.group(1) == "config_path":
            got = string_at(clean, at)
            if got is None:
                unreadable.append(clean[at:].split("\n", 1)[0].strip())
            else:
                found.append(got[0])
            continue
        if not clean.startswith("[", at):
            unreadable.append(clean[at:].split("\n", 1)[0].strip())
            continue
        j = at + 1
        while j < len(clean):
            while j < len(clean) and clean[j] in " \t\r\n,":
                j += 1
            if clean.startswith("]", j):
                break
            got = string_at(clean, j)
            if got is None:
                unreadable.append(clean[j:].split("\n", 1)[0].strip())
                break
            found.append(got[0])
            j = got[1]
    return found, unreadable


def component_of(path: str) -> str | None:
    """The component a dependency path names: its last element, or None if that is
    computed."""
    name = PurePosixPath(path.rstrip("/")).name
    return name if name and "${" not in name else None


class Leaves:
    """The workload leaves, by component: the environments each has a leaf in, the
    components each depends on, and the first leaf each was seen in."""

    def __init__(self) -> None:
        self.envs: set[str] = set()
        self.where: dict[str, dict[str, str]] = {}  # component -> environment -> leaf
        self.deps: dict[str, set[str]] = {}
        self.findings: list[str] = []
        self.count = 0


def read_leaves(root: Path) -> Leaves:
    leaves = Leaves()
    for rel in tracked(root, "live/aws/workload-*"):
        m = LEAF.match(rel)
        if not m:
            continue
        env = f"{m.group(1)}/{m.group(2)}"
        component = m.group(3)
        leaves.envs.add(env)
        leaves.count += 1
        leaves.where.setdefault(component, {})[env] = rel
        deps = leaves.deps.setdefault(component, set())
        files = [rel]
        try:
            text = (root / rel).read_text()
        except (OSError, UnicodeDecodeError) as e:
            leaves.findings.append(f"{rel}: unreadable ({type(e).__name__})")
            continue
        included = ENVCOMMON.search(blank_comments(text))
        if included:
            files.append(f"live/_envcommon/aws/{included.group(1)}.hcl")
        for f in files:
            try:
                body = text if f == rel else (root / f).read_text()
            except (OSError, UnicodeDecodeError) as e:
                leaves.findings.append(f"{rel}: includes {f}, which is unreadable ({type(e).__name__})")
                continue
            paths, unreadable = dependency_paths(body)
            for value in unreadable:
                leaves.findings.append(f"{f}: a dependency path `{value}` is not a quoted string, so "
                                       f"what {component} depends on cannot be read")
            for path in paths:
                name = component_of(path)
                if name is None:
                    leaves.findings.append(f"{f}: the dependency path \"{path}\" ends in an "
                                           f"interpolation, so what {component} depends on cannot be read")
                else:
                    deps.add(name)
    return leaves


def read_steps(root: Path) -> tuple[list[tuple[int, int, str, str]], list[str]]:
    """((line, number, component, clause) for each entry of the per-environment list,
    findings for anything that does not read as one)."""
    try:
        lines = (root / ORDER_DOC).read_text().split("\n")
    except (OSError, UnicodeDecodeError) as e:
        return [], [f"{ORDER_DOC}: unreadable ({type(e).__name__})"]
    start = next((i for i, line in enumerate(lines) if line.startswith(ORDER_HEADING)), None)
    fence = None if start is None else next(
        (i for i in range(start + 1, len(lines)) if lines[i].startswith("```")), None)
    if fence is None:
        return [], [f"{ORDER_DOC}: has no fenced list under a \"{ORDER_HEADING}\" heading, so "
                    f"there is no per-environment order to check"]
    steps: list[tuple[int, int, str, str]] = []
    findings: list[str] = []
    for i in range(fence + 1, len(lines)):
        line = lines[i]
        if line.startswith("```"):
            break
        if not line.strip():
            continue
        m = ENTRY.match(line.strip())
        if not m:
            findings.append(f"{ORDER_DOC}:{i + 1}: `{line.strip()}` does not read as "
                            f"`N. <component> (depends on A + B)` or `N. <component> (standalone)`")
            continue
        steps.append((i + 1, int(m.group(1)), m.group(2), m.group(3) or ""))
    return steps, findings


def declared(clause: str) -> set[str] | None:
    """The components a step's clause says it depends on, or None if it says neither
    'depends on' nor 'standalone'."""
    head = clause.split(";", 1)[0].strip()
    if head == "standalone":
        return set()
    if head.startswith("depends on "):
        names = [n.strip() for n in head[len("depends on "):].split("+")]
        return set(names) if all(names) else None
    return None


def check_order(steps: list[tuple[int, int, str, str]], leaves: Leaves,
                exempt: dict[str, str]) -> list[str]:
    findings: list[str] = []
    index: dict[str, int] = {}
    for n, (line, number, component, _) in enumerate(steps, start=1):
        if number != n:
            findings.append(f"{ORDER_DOC}:{line}: {component} is numbered {number}, where the "
                            f"list has reached {n}")
        if component in index:
            findings.append(f"{ORDER_DOC}:{line}: {component} is listed twice")
            continue
        index[component] = n
    for line, _, component, clause in steps:
        if component in exempt:
            findings.append(f"{ORDER_DOC}:{line}: {component} is listed, and EXEMPT leaves it out "
                            f"({exempt[component]}); drop one of them")
            continue
        if component not in leaves.where:
            findings.append(f"{ORDER_DOC}:{line}: lists {component}, which no workload leaf deploys")
            continue
        missing = sorted(leaves.envs - set(leaves.where[component]))
        if missing:
            findings.append(f"{ORDER_DOC}:{line}: {component} has no leaf in {', '.join(missing)}, so "
                            f"this order is not the same in every workload environment")
        deps = leaves.deps[component]
        for dep in sorted(deps):
            if dep in exempt:
                findings.append(f"{ORDER_DOC}:{line}: {component} depends on {dep}, which this "
                                f"order leaves out ({exempt[dep]})")
            elif dep in index and index[dep] > index[component]:
                findings.append(f"{ORDER_DOC}:{line}: {component} applies before {dep}, which its "
                                f"leaves depend on, so its plan fails")
        says = declared(clause)
        if says is None:
            findings.append(f"{ORDER_DOC}:{line}: {component}'s note says neither "
                            f"\"depends on A + B\" nor \"standalone\"")
            continue
        for dep in sorted(deps - says):
            findings.append(f"{ORDER_DOC}:{line}: {component}'s leaves depend on {dep}, which "
                            f"its entry does not name" + (" (it says standalone)" if not says else ""))
        for dep in sorted(says - deps):
            findings.append(f"{ORDER_DOC}:{line}: {component}'s entry names {dep}, which its "
                            f"leaves do not depend on")
    for component in sorted(set(leaves.where) - set(index) - set(exempt)):
        first = sorted(leaves.where[component].values())[0]
        findings.append(f"{first}: {component} has a workload leaf and no entry in {ORDER_DOC}'s "
                        f"per-environment order; list it, or give EXEMPT its reason")
    for component in sorted(set(exempt) - set(leaves.where)):
        findings.append(f"scripts/check-deploy-order.py: EXEMPT names {component}, which no "
                        f"workload leaf deploys; drop the exemption")
    return findings


def check_guide(root: Path, leaves: Leaves, exempt: dict[str, str]) -> tuple[list[str], int]:
    try:
        lines = (root / GUIDE_DOC).read_text().split("\n")
    except (OSError, UnicodeDecodeError) as e:
        return [f"{GUIDE_DOC}: unreadable ({type(e).__name__})"], 0
    applies: list[tuple[int, str]] = []
    fenced = False
    for i, row in enumerate(lines, start=1):
        if row.lstrip().startswith("```"):
            fenced = not fenced
            continue
        m = APPLY.match(row) if fenced else None
        if m:
            applies.append((i, m.group(1)))
    findings: list[str] = []
    applied_at: dict[str, int] = {}
    for line, component in applies:
        applied_at.setdefault(component, line)
    for line, component in applies:
        if component in exempt:
            continue
        if component not in leaves.where:
            findings.append(f"{GUIDE_DOC}:{line}: applies {component}, which no workload leaf deploys")
            continue
        for dep in sorted(leaves.deps[component] - set(exempt)):
            at = applied_at.get(dep)
            if at is None:
                findings.append(f"{GUIDE_DOC}:{line}: applies {component}, and never {dep}, which "
                                f"its leaves depend on")
            elif at > line:
                findings.append(f"{GUIDE_DOC}:{line}: applies {component} before {dep} (line {at}), "
                                f"which its leaves depend on")
    return findings, len(applies)


def check(root: Path = ROOT, exempt: dict[str, str] | None = None, min_steps: int = MIN_STEPS,
          min_leaves: int = MIN_LEAVES, min_applies: int = MIN_APPLIES) -> int:
    exempt = EXEMPT if exempt is None else exempt
    visible, why = repo_is_visible(root)
    if not visible:
        print(f"::error::{why}")
        return 2
    leaves = read_leaves(root)
    steps, findings = read_steps(root)
    findings = leaves.findings + findings + check_order(steps, leaves, exempt)
    guide_findings, applies = check_guide(root, leaves, exempt)
    findings += guide_findings
    for finding in findings:
        print(f"::error::{finding}")
    if findings:
        print(f"✗ {len(findings)} way(s) a deploy document applies a component before what it "
              f"depends on, or misstates what that is")
        return 1
    if len(steps) < min_steps or leaves.count < min_leaves or applies < min_applies:
        print(f"::error::read {len(steps)} listed component(s), {leaves.count} workload leaf(s) and "
              f"{applies} apply(s) in the guide, expected at least {min_steps}, {min_leaves} and "
              f"{min_applies}. The scan did not see the tree and refuses to report a pass.")
        return 1
    print(f"✓ {ORDER_DOC} applies each of {len(steps)} component(s) after what its leaves depend on "
          f"in all {len(leaves.envs)} workload environment(s), and says what that is; {GUIDE_DOC}'s "
          f"{applies} apply(s) each follow what they depend on")
    return 0


# ---------------------------------------------------------------- self-test

def leaf(*deps: str, envcommon: str | None = None, paths: tuple[str, ...] = (), extra: str = "") -> str:
    text = ""
    if envcommon:
        text += ('include "envcommon" {\n  path = "${dirname(find_in_parent_folders("cloud.hcl"))}'
                 f'/../_envcommon/aws/{envcommon}.hcl"\n}}\n')
    for dep in deps:
        text += f'dependency "{dep}" {{\n  config_path = "../{dep}"\n}}\n'
    if paths:
        text += "dependencies {\n  paths = [" + ", ".join(f'"../{p}"' for p in paths) + "]\n}\n"
    return text + extra


ORDER = (
    "1. network                    (standalone)",
    "2. cluster                    (depends on network)",
    "3. addons                     (depends on cluster)",
    "4. dns                        (standalone; the zone)",
    "5. bootstrap                  (depends on cluster + addons + dns)",
)


def order_doc(*entries: str, heading: str = ORDER_HEADING) -> str:
    return f"# Operations\n\n{heading} (development -> staging -> production)\n\n```\n" + \
        "\n".join(entries) + "\n```\n\nPlanned in this order.\n"


APPLIES = ("network", "cluster", "addons", "dns", "bootstrap")


def guide_doc(*components: str) -> str:
    rows = [f"task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT={c}"
            for c in components]
    prefixes = {"dns": "DNS_DOMAIN=<the environment's domain> ", "cluster": 'TF_VAR_note="a b" ',
                "addons": "TF_VAR_other='c d' "}
    rows = [prefixes.get(r.rsplit("=", 1)[1], "") + r for r in rows]
    return ("# First deploy\n\nRun `task apply ... COMPONENT=bootstrap` last.\n\n```bash\n"
            + "\n".join(rows) + "\n```\n")


def base_leaves(**more: str) -> dict[str, str]:
    """network, cluster (whose dependency comes from envcommon), addons, dns (with a
    commented-out dependency) and bootstrap (whose dependencies are paths), plus more."""
    return {
        "network": leaf(),
        "cluster": leaf(envcommon="cluster"),
        "addons": leaf("cluster"),
        "dns": leaf(extra='# dependency "x" {\n#   config_path = "../bootstrap"\n# }\n'),
        "bootstrap": leaf("cluster", paths=("addons", "dns")),
        **more,
    }


def tree(order: str | None = None, guide: str | None = None,
         leaves: dict[str, str] | None = None,
         per_env: dict[tuple[str, str], str | None] | None = None) -> dict[str, str | bytes]:
    """A fixture tree: the same leaves in three workload environments, with per_env
    replacing ((env, component) -> text) or removing (-> None) one environment's leaf."""
    base = base_leaves() if leaves is None else leaves
    files: dict[str, str | bytes] = {
        ORDER_DOC: order_doc(*ORDER) if order is None else order,
        GUIDE_DOC: guide_doc(*APPLIES) if guide is None else guide,
        "live/_envcommon/aws/cluster.hcl": leaf("network"),
    }
    for env in ("development", "staging", "production"):
        for component, text in base.items():
            if per_env and (env, component) in per_env:
                replaced = per_env[(env, component)]
                if replaced is None:
                    continue
                text = replaced
            files[f"live/aws/workload-{env}/us-east-1/{env}/{component}/terragrunt.hcl"] = text
    return files


def fixture(files: dict[str, str | bytes], git: bool = True) -> tempfile.TemporaryDirectory:
    tmp = tempfile.TemporaryDirectory(prefix="deploy-order-self-test-")
    root = Path(tmp.name)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        if isinstance(text, bytes):
            (root / rel).write_bytes(text)
        else:
            (root / rel).write_text(text)
    if git:
        subprocess.run(["git", "init", "-q", str(root)], check=True, timeout=60)
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True, timeout=60)
    return tmp


def run(fn, *args) -> tuple[int, str]:
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        status = fn(*args)
    return status, out.getvalue()


def swapped(entries: tuple[str, ...], a: int, b: int) -> tuple[str, ...]:
    """entries with the components of a and b (0-based) swapped, numbering kept."""
    rows = list(entries)
    head = [r.split(".", 1)[0] for r in rows]
    rest = [r.split(".", 1)[1] for r in rows]
    rest[a], rest[b] = rest[b], rest[a]
    return tuple(f"{h}.{r}" for h, r in zip(head, rest))


def replaced(entries: tuple[str, ...], old: str, new: str) -> tuple[str, ...]:
    return tuple(r.replace(old, new) for r in entries)


GHOST = {"ghost": "a reason"}
OIDC = {"oidc": "applied once per account, locally"}

# (name, files, exempt, floors (steps, leaves, applies), status, text the output holds)
Case = tuple[str, dict[str, str | bytes], dict[str, str], tuple[int, int, int], int, str]
CASES: list[Case] = [
    ("the documents agree with the leaves", tree(), {}, (5, 15, 5), 0,
     "✓ docs/operations.md applies each of 5 component(s)"),
    ("a step ahead of what it depends on", tree(order=order_doc(*swapped(ORDER, 3, 4))), {},
     (1, 1, 1), 1, "docs/operations.md:9: bootstrap applies before dns, which its leaves depend on"),
    ("an entry that leaves out a dependency read through dependencies paths",
     tree(order=order_doc(*replaced(ORDER, "cluster + addons + dns", "cluster + addons"))), {},
     (1, 1, 1), 1, "bootstrap's leaves depend on dns, which its entry does not name"),
    ("an entry that leaves out a dependency read only through envcommon",
     tree(order=order_doc(*replaced(ORDER, "(depends on network)", "(standalone)"))), {},
     (1, 1, 1), 1, "cluster's leaves depend on network, which its entry does not name (it says standalone)"),
    ("an entry that names one the leaves do not read",
     tree(order=order_doc(*replaced(ORDER, "(depends on cluster)", "(depends on cluster + dns)"))), {},
     (1, 1, 1), 1, "addons's entry names dns, which its leaves do not depend on"),
    ("an entry that says neither", tree(order=order_doc(*replaced(ORDER, "(standalone; the zone)", "(the zone)"))),
     {}, (1, 1, 1), 1, "dns's note says neither"),
    ("an entry with no note", tree(order=order_doc(*replaced(ORDER, "                    (depends on network)", ""))),
     {}, (1, 1, 1), 1, "docs/operations.md:7: cluster's note says neither"),
    ("a dependency in one environment only",
     tree(per_env={("production", "addons"): leaf("cluster", "dns")}), {}, (1, 1, 1), 1,
     "addons's leaves depend on dns, which its entry does not name"),
    ("a component with a leaf and no entry", tree(leaves=base_leaves(extra=leaf())), {}, (1, 1, 1), 1,
     "extra has a workload leaf and no entry"),
    ("an entry no leaf deploys", tree(order=order_doc(*ORDER, "6. ghost                      (standalone)")), {},
     (1, 1, 1), 1, "lists ghost, which no workload leaf deploys"),
    ("a component missing from one environment", tree(per_env={("staging", "dns"): None}), {}, (1, 1, 1), 1,
     "dns has no leaf in workload-staging/staging"),
    ("an exempt component left out, and applied in the guide after a continued line",
     tree(leaves=base_leaves(oidc=leaf()),
          guide=guide_doc(*APPLIES) + "\n```bash\nTERRAGRUNT_ACCOUNT_ID=<id> \\\n"
                "  task apply ACCOUNT=workload-development COMPONENT=oidc\n```\n"),
     OIDC, (1, 1, 1), 0, "docs/first-deploy-aws.md's 6 apply(s)"),
    ("an exempt component that is listed",
     tree(order=order_doc(*ORDER, "6. oidc                       (standalone)"), leaves=base_leaves(oidc=leaf())),
     OIDC, (1, 1, 1), 1, "oidc is listed, and EXEMPT leaves it out"),
    ("a listed component that depends on an exempt one",
     tree(leaves=base_leaves(oidc=leaf(), addons=leaf("cluster", "oidc"))),
     OIDC, (1, 1, 1), 1, "addons depends on oidc, which this order leaves out"),
    ("an exemption no leaf needs", tree(), GHOST, (1, 1, 1), 1, "EXEMPT names ghost, which no workload leaf deploys"),
    ("an entry numbered out of order", tree(order=order_doc(*replaced(ORDER, "3. addons", "4. addons"))), {},
     (1, 1, 1), 1, "addons is numbered 4, where the list has reached 3"),
    ("an entry listed twice", tree(order=order_doc(*ORDER, "6. dns                        (standalone)")), {},
     (1, 1, 1), 1, "dns is listed twice"),
    ("a line that does not read as an entry",
     tree(order=order_doc(*replaced(ORDER, "(depends on cluster)", "depends on cluster"))), {},
     (1, 1, 1), 1, "does not read as"),
    ("no per-environment list", tree(order=order_doc(*ORDER, heading="### Some Other Order")), {}, (1, 1, 1), 1,
     "has no fenced list under"),
    ("a dependency path that is not a string", tree(per_env={("development", "dns"): 'dependency "x" {\n'
                                                              '  config_path = local.where\n}\n'}),
     {}, (1, 1, 1), 1, "is not a quoted string"),
    ("a dependency path that ends in an interpolation",
     tree(per_env={("development", "dns"): 'dependency "x" {\n  config_path = "../${local.where}"\n}\n'}),
     {}, (1, 1, 1), 1, "ends in an interpolation"),
    ("an unreadable dependencies list",
     tree(per_env={("development", "dns"): "dependencies {\n  paths = local.where\n}\n"}),
     {}, (1, 1, 1), 1, "is not a quoted string"),
    ("an interpolation that holds quotes",
     tree(per_env={("development", "dns"): 'dependency "x" {\n  config_path = '
                                           '"${dirname(find_in_parent_folders("env.hcl"))}/network"\n}\n'}),
     {}, (1, 1, 1), 1, "dns's leaves depend on network, which its entry does not name"),
    ("the guide applies a component before what it depends on",
     tree(guide=guide_doc("network", "cluster", "addons", "bootstrap", "dns")), {}, (1, 1, 1), 1,
     "docs/first-deploy-aws.md:9: applies bootstrap before dns (line 10)"),
    ("the guide never applies a dependency", tree(guide=guide_doc("network", "cluster", "addons", "bootstrap")),
     {}, (1, 1, 1), 1, "applies bootstrap, and never dns"),
    ("the guide applies a component no leaf deploys", tree(guide=guide_doc(*APPLIES, "ghost")), {},
     (1, 1, 1), 1, "applies ghost, which no workload leaf deploys"),
    ("a long run of assignments that applies nothing",
     tree(guide=guide_doc(*APPLIES) + "\n```bash\n" + 'A="" ' * 40 + "echo done\n```\n"), {}, (1, 1, 1), 0,
     "docs/first-deploy-aws.md's 5 apply(s)"),
    ("too few entries, leaves or applies", tree(), {}, (99, 1, 1), 1, "refuses to report a pass"),
    ("an unreadable order document", {**tree(), ORDER_DOC: b"\xff\xfe"}, {}, (1, 1, 1), 1,
     "docs/operations.md: unreadable (UnicodeDecodeError)"),
    ("an unreadable guide", {**tree(), GUIDE_DOC: b"\xff\xfe"}, {}, (1, 1, 1), 1,
     "docs/first-deploy-aws.md: unreadable (UnicodeDecodeError)"),
    ("an unreadable leaf", tree(per_env={("staging", "dns"): None}) | {
        "live/aws/workload-staging/us-east-1/staging/dns/terragrunt.hcl": b"\xff\xfe"}, {}, (1, 1, 1), 1,
     "staging/dns/terragrunt.hcl: unreadable (UnicodeDecodeError)"),
    ("an envcommon file that is missing",
     tree(per_env={("development", "addons"): leaf("cluster", envcommon="nowhere")}), {}, (1, 1, 1), 1,
     "includes live/_envcommon/aws/nowhere.hcl, which is unreadable"),
]


def self_test(cases=tuple(CASES), meta: bool = True) -> int:
    failures: list[str] = []
    for name, files, exempt, (steps, leaves, applies), want, says in cases:
        with fixture(files) as tmp:
            status, output = run(check, Path(tmp), exempt, steps, leaves, applies)
        if status != want or says not in output:
            failures.append(f"{name}: exit {status}, wanted {want} with {says!r}\n"
                            + "".join(f"      {line}\n" for line in output.splitlines()[-4:]))
    with fixture(tree(), git=False) as tmp:
        status, output = run(check, Path(tmp), {}, 1, 1, 1)
    if status != 2 or "git" not in output:
        failures.append(f"a tree git does not track: exit {status}, wanted 2 naming git\n      {output}")
    for args in (["--bogus"], ["--self-test", "extra"]):
        status, output = run(cli, args)
        if status != 2:
            failures.append(f"arguments {args}: exit {status}, wanted 2\n      {output.strip()}")
    if meta:
        # A self-test over a case it gets wrong must fail, or it proves nothing.
        wrong: list[Case] = [("a step ahead of what it depends on, expected to pass",
                  tree(order=order_doc(*swapped(ORDER, 3, 4))), {}, (1, 1, 1), 0, "✓")]
        if run(self_test, wrong, False)[0] == 0:
            failures.append("a self-test whose case expects a misordered list to pass did not fail")
    if failures:
        print("check-deploy-order.py --self-test FAILED:")
        for failure in failures:
            print("  - " + failure)
        return 1
    print(f"check-deploy-order.py --self-test: {len(cases)} tree(s), a tree git does not track and "
          f"its arguments behave as the rules say, and a self-test over a wrong case fails.")
    return 0


def cli(args: list[str]) -> int:
    if not args:
        return check()
    if args == ["--self-test"]:
        return self_test()
    print("usage: check-deploy-order.py [--self-test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
