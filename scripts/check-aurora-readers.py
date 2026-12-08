#!/usr/bin/env python3
"""Every workload environment runs the Aurora readers set for it.

WHY THIS EXISTS

When an Aurora cluster's writer fails, a reader in another zone is promoted in
about half a minute; with no reader, the cluster waits minutes for Aurora to
replace the instance. Production runs one reader beside each cluster's first
instance, and development and staging run none. The count is a leaf input. A
leaf that drops it, or a production druid tenant added without it, still plans
and applies with no reader, and nothing reports the missing failover target
until the writer fails. That is what this checks.

WHAT IT CHECKS

In each workload environment directory (live/aws/workload-*/<region>/<env>/):

  tenant-substrate  relational_readers: the readers a relational datastore runs
                    when its Platform CR sets none of its own.
  druid             every tenant's rds_readers.

Each must resolve to that environment's count in EXPECTED: 1 in production, 0
in development and staging. A leaf's input holds over its envcommon file's, as
terragrunt merges them. An input that neither sets takes the component's
default: relational_readers' default in components/aws/tenant-substrate/
variables.tf, or rds_readers' optional() default in components/aws/druid/
variables.tf. The gate reads literals, so a value it cannot read as a whole
number is refused rather than trusted. Comments are blanked first, so a
commented-out input sets nothing.

It reads only the leaves, their envcommon files and the component defaults. A
relational datastore whose Platform CR sets readers of its own runs that count
in every environment, by design, and nothing here checks it.

ANTI-VACUITY

It refuses to report a pass unless it read both component defaults, and in
every environment EXPECTED names, a tenant-substrate leaf and a druid leaf with
at least one tenant. A scan that stops seeing a leaf fails rather than passing
over it.

Exit 0 = every environment runs its readers. Exit 1 = otherwise.
`--self-test` proves each refusal and acceptance above on fixture trees, and
that a self-test over a wrong case fails.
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
from typing import Callable

from _hcl import blank_comments, items

ROOT = Path(__file__).resolve().parent.parent
ENVCOMMON = "live/_envcommon/aws"
EXPECTED = {"development": 0, "staging": 0, "production": 1}
COMPONENTS = ("tenant-substrate", "druid")
LEAF = re.compile(r"live/aws/workload-[^/]+/[^/]+/(?P<env>[^/]+)/(?P<component>druid|tenant-substrate)/terragrunt\.hcl")
SUBSTRATE_VARIABLES = "components/aws/tenant-substrate/variables.tf"
DRUID_VARIABLES = "components/aws/druid/variables.tf"
RDS_READERS_DEFAULT = re.compile(r"\brds_readers\s*=\s*optional\(\s*number\s*,\s*(\d+)\s*\)")
WHOLE = re.compile(r"\d+")
CONSEQUENCE = ("Production runs one reader beside each cluster's first instance, so a failover "
               "promotes it in about half a minute; development and staging run none.")


@dataclass(frozen=True)
class Value:
    """One attribute's expression, and where it was read."""
    expression: str
    rel: str
    text: str   # the comment-blanked text of the file it was read from
    inner: int  # the expression's offset into that text

    @property
    def where(self) -> str:
        return f"{self.rel}:{self.text.count(chr(10), 0, self.inner) + 1}"


def git_files(root: Path, pattern: str) -> list[str]:
    return subprocess.run(["git", "-C", str(root), "ls-files", pattern],
                          capture_output=True, text=True, check=True, timeout=60).stdout.split()


def attributes(rel: str, text: str, body: str, base: int) -> dict[str, Value]:
    return {it.name: Value(it.value, rel, text, it.inner)
            for it in items(body, base) if it.kind == "attr"}


def inputs(root: Path, rel: str) -> dict[str, Value]:
    """The top-level attributes of one terragrunt file's `inputs` block."""
    path = root / rel
    if not path.is_file():
        return {}
    text = blank_comments(path.read_text())
    for top in items(text):
        if top.kind == "attr" and top.name == "inputs" and top.value.startswith("{"):
            return attributes(rel, text, top.value[1:-1], top.inner + 1)
    return {}


def entries(value: Value) -> dict[str, dict[str, Value]]:
    """Each object in a map literal, as its attributes; nothing if it is not one."""
    if not value.expression.startswith("{"):
        return {}
    return {it.name: attributes(value.rel, value.text, it.value[1:-1], it.inner + 1)
            for it in items(value.expression[1:-1], value.inner + 1)
            if it.kind == "attr" and it.value.startswith("{")}


def substrate_default(root: Path) -> int | None:
    path = root / SUBSTRATE_VARIABLES
    if not path.is_file():
        return None
    for top in items(blank_comments(path.read_text())):
        if top.kind == "block" and top.name == "variable" and top.labels == ("relational_readers",):
            for it in items(top.value):
                if it.kind == "attr" and it.name == "default" and WHOLE.fullmatch(it.value):
                    return int(it.value)
    return None


def druid_default(root: Path) -> int | None:
    path = root / DRUID_VARIABLES
    m = RDS_READERS_DEFAULT.search(blank_comments(path.read_text())) if path.is_file() else None
    return int(m.group(1)) if m else None


def finding(name: str, value: Value | None, default: int, env: str, where: str) -> str | None:
    want = EXPECTED[env]
    if value is None:
        if default == want:
            return None
        return f"{where}: sets no {name}, so it takes the component's default of {default}; {env} runs {want}."
    if not WHOLE.fullmatch(value.expression):
        return (f"{value.where}: {name} = {value.expression} is not a whole number this gate can "
                f"read, so it cannot tell how many readers {env} runs. Write the number.")
    if int(value.expression) != want:
        return f"{value.where}: {name} = {value.expression}; {env} runs {want}."
    return None


def check(root: Path = ROOT) -> int:
    substrate, druid = substrate_default(root), druid_default(root)
    if substrate is None or druid is None:
        print(f"✗ could not read relational_readers' default in {SUBSTRATE_VARIABLES} or "
              f"rds_readers' optional() default in {DRUID_VARIABLES}; refusing to report a pass "
              f"over inputs it cannot resolve.")
        return 1

    seen: set[tuple[str, str]] = set()
    findings: list[str] = []
    for rel in sorted(git_files(root, "live/aws/workload-*/*/*/*/terragrunt.hcl")):
        m = LEAF.fullmatch(rel)
        if not m:
            continue
        env, component = m.group("env"), m.group("component")
        if env not in EXPECTED:
            findings.append(f"{rel}:1: {env} is not an environment this gate holds a reader count "
                            f"for. Add it to EXPECTED with the count it runs.")
            continue
        merged = {**inputs(root, f"{ENVCOMMON}/{component}.hcl"), **inputs(root, rel)}
        if component == "tenant-substrate":
            seen.add((env, component))
            found = finding("relational_readers", merged.get("relational_readers"), substrate, env,
                            f"{rel}:1")
            findings += [found] if found else []
            continue
        tenants = merged.get("tenants")
        for tenant, values in (entries(tenants) if tenants else {}).items():
            seen.add((env, component))
            found = finding(f"tenant {tenant}'s rds_readers", values.get("rds_readers"), druid, env,
                            tenants.where if tenants else rel)
            findings += [found] if found else []

    unseen = [f"{component} in {env}" for env in EXPECTED for component in COMPONENTS
              if (env, component) not in seen]
    if unseen:
        print(f"✗ read no tenant-substrate leaf, or no druid tenant, for {', '.join(unseen)}; "
              f"refusing to report a pass over a scan that may have stopped seeing them.")
        return 1
    if findings:
        for f in findings:
            print(f)
        print(f"✗ {len(findings)} Aurora reader count(s) differ from their environment's. {CONSEQUENCE}")
        return 1
    print(f"✓ every tenant-substrate leaf and druid tenant in {', '.join(EXPECTED)} runs its "
          f"environment's Aurora readers")
    return 0


# ---------------------------------------------------------------- self-test

def leaf_path(env: str, component: str, account_env: str | None = None) -> str:
    return f"live/aws/workload-{account_env or env}/us-east-1/{env}/{component}/terragrunt.hcl"


def druid_leaf(*tenants: str) -> str:
    return "inputs = {\n  tenants = {\n" + "".join(tenants) + "  }\n}\n"


def druid_tenant(name: str, readers: str = "") -> str:
    return f"    {name} = {{\n      rds_min_acu = 1\n{readers}    }}\n"


def substrate_leaf(readers: str = "") -> str:
    return 'inputs = {\n  tenants = jsondecode(file("tenants.generated.json"))\n' + readers + "}\n"


ONE_READER = "      rds_readers = 1\n"
RELATIONAL_ONE = "  relational_readers = 1\n"
SUBSTRATE_VARS = 'variable "relational_readers" {\n  type    = number\n  default = 0\n}\n'
DRUID_VARS = 'variable "tenants" {\n  type = map(object({\n    rds_readers = optional(number, 0)\n  }))\n}\n'
COMMON = 'terraform {\n  source = "x"\n}\n\ninputs = {\n  team = "data"\n}\n'


def tree(**override: str | None) -> dict[str, str]:
    """A tree that passes; each keyword replaces (or, as None, removes) one file."""
    files = {
        SUBSTRATE_VARIABLES: SUBSTRATE_VARS,
        DRUID_VARIABLES: DRUID_VARS,
        f"{ENVCOMMON}/druid.hcl": COMMON,
        f"{ENVCOMMON}/tenant-substrate.hcl": COMMON,
        leaf_path("development", "druid"): druid_leaf(druid_tenant("default")),
        leaf_path("staging", "druid"): druid_leaf(druid_tenant("default")),
        leaf_path("production", "druid"): druid_leaf(druid_tenant("default", ONE_READER)),
        leaf_path("development", "tenant-substrate"): substrate_leaf(),
        leaf_path("staging", "tenant-substrate"): substrate_leaf(),
        leaf_path("production", "tenant-substrate"): substrate_leaf(RELATIONAL_ONE),
    }
    keys = {"prod_druid": leaf_path("production", "druid"),
            "prod_substrate": leaf_path("production", "tenant-substrate"),
            "staging_druid": leaf_path("staging", "druid"),
            "staging_substrate": leaf_path("staging", "tenant-substrate"),
            "dev_substrate": leaf_path("development", "tenant-substrate"),
            "common_substrate": f"{ENVCOMMON}/tenant-substrate.hcl",
            "substrate_vars": SUBSTRATE_VARIABLES,
            "druid_vars": DRUID_VARIABLES}
    for key, text in override.items():
        rel = keys.get(key, key)
        if text is None:
            files.pop(rel, None)
        else:
            files[rel] = text
    return files


COMMON_ONE = COMMON.replace('team = "data"', 'team = "data"\n  relational_readers = 1')
CASES: list[tuple[str, dict[str, str], int, str]] = [
    ("the tree as set passes", tree(), 0, "runs its environment's Aurora readers"),
    ("a production druid tenant with no rds_readers fails",
     tree(prod_druid=druid_leaf(druid_tenant("default"))), 1,
     "sets no tenant default's rds_readers, so it takes the component's default of 0; production runs 1"),
    ("every production druid tenant is read, not only the first",
     tree(prod_druid=druid_leaf(druid_tenant("default", ONE_READER), druid_tenant("second"))), 1,
     "sets no tenant second's rds_readers"),
    ("production without relational_readers fails",
     tree(prod_substrate=substrate_leaf()), 1, "sets no relational_readers"),
    ("staging running a reader fails",
     tree(staging_substrate=substrate_leaf(RELATIONAL_ONE)), 1, "relational_readers = 1; staging runs 0"),
    ("staging druid running a reader fails",
     tree(staging_druid=druid_leaf(druid_tenant("default", ONE_READER))), 1,
     "tenant default's rds_readers = 1; staging runs 0"),
    ("a commented-out input sets nothing",
     tree(prod_substrate=substrate_leaf("  # relational_readers = 1\n")), 1, "sets no relational_readers"),
    ("an expression the gate cannot read is refused",
     tree(prod_substrate=substrate_leaf("  relational_readers = local.readers\n")), 1,
     "is not a whole number this gate can read"),
    ("envcommon's input counts in every environment",
     tree(common_substrate=COMMON_ONE), 1, "relational_readers = 1; development runs 0"),
    ("a leaf's input holds over envcommon's",
     tree(common_substrate=COMMON_ONE, prod_substrate=substrate_leaf(),
          dev_substrate=substrate_leaf("  relational_readers = 0\n"),
          staging_substrate=substrate_leaf("  relational_readers = 0\n")), 0,
     "runs its environment's Aurora readers"),
    ("a changed component default counts where no leaf sets one",
     tree(substrate_vars=SUBSTRATE_VARS.replace("default = 0", "default = 1")), 1,
     "takes the component's default of 1; development runs 0"),
    ("an unreadable component default refuses",
     tree(druid_vars=DRUID_VARS.replace("optional(number, 0)", "number")), 1,
     "could not read relational_readers' default"),
    ("a missing leaf refuses", tree(staging_druid=None), 1, "druid in staging"),
    ("a druid leaf with no tenant refuses", tree(staging_druid=druid_leaf()), 1, "druid in staging"),
    ("an environment with no count set fails",
     tree(**{leaf_path("qa", "druid"): druid_leaf(druid_tenant("default"))}), 1,
     "qa is not an environment this gate holds a reader count for"),
]


def fixture(files: dict[str, str]) -> tempfile.TemporaryDirectory[str]:
    tmp = tempfile.TemporaryDirectory(prefix="aurora-readers-self-test-")
    root = Path(tmp.name)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "init", "-q", str(root)], check=True, timeout=60)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True, timeout=60)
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
        wrong = ((CASES[1][0], CASES[1][1], 0, "runs its environment's Aurora readers"),)
        if run(self_test, wrong, False)[0] == 0:
            failures.append("a self-test whose case expects a production tenant with no reader "
                            "to pass did not fail")
    if failures:
        print("check-aurora-readers.py --self-test FAILED:")
        for f in failures:
            print("  - " + f)
        return 1
    print(f"check-aurora-readers.py --self-test: {len(cases)} case(s) behave as the rules say, "
          f"and a self-test over a wrong case fails.")
    return 0


def cli(args: list[str]) -> int:
    if not args:
        return check()
    if args == ["--self-test"]:
        return self_test()
    print("usage: check-aurora-readers.py [--self-test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
