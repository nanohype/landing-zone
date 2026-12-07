#!/usr/bin/env python3
"""check-role-boundaries.py — every IAM role this tree creates carries a boundary its component controls.

WHY

A permissions boundary is the ceiling on what a role can ever be granted, and it holds
only on a role it is attached to. A role created without one is outside it entirely,
and nothing about that role looks wrong: it plans, applies and works. The fleet roles
show what that costs. Their CreateRole is conditioned on iam:PermissionsBoundary, so a
component that creates one role without the vend boundary fails a fleet vend at apply,
after a plan that showed nothing. In a single account nothing refuses it, and the
unbounded role simply exists.

Every component that creates a role takes the boundary one of two ways: from a
boundary input its caller sets (permissions_boundary_arn, or a prefixed one such as
cluster_permissions_boundary_arn), or from a boundary policy it creates itself, as
fleet-hub, fleet-vend, fleet-unwedge, portal-hub, portal-spoke, break-glass and
github-oidc do. Each of those was wired by hand, site by site. This check holds every
site, including the next one, to the same rule.

WHAT IT READS

Every module directory under components/, modules/ and fleet/, through the reader in
_hcl.py, and in each one:

  - every aws_iam_role and aws_iam_user resource, and its permissions_boundary;
  - every call to a local module that creates roles, at any depth, and the boundary
    inputs those roles read, which the call must set;
  - every call to a registry module, the roles REGISTRY_ROLES says the call creates
    for the inputs it sets, and the input that takes each role's boundary.

THE RULES

  1. EVERY ROLE CARRIES A BOUNDARY. A role resource with no permissions_boundary, or a
     call that leaves a role's boundary input unset, is reported. Nothing defaults a
     boundary on: an unset input reaches IAM as no boundary at all.
  2. ONE ITS COMPONENT CONTROLS. The expression must resolve, through locals and
     conditionals, to:
       - a boundary input: a variable of that module whose name ends in
         permissions_boundary or permissions_boundary_arn;
       - a policy that module creates: aws_iam_policy.<name>.arn, or an ARN the module
         builds from that policy's own name and path (github-oidc builds its
         boundary's ARN because the boundary's document names itself);
       - null or "" in one branch of a conditional whose other branch is one of the
         above, the way an unset input reaches IAM as no boundary.
     A literal ARN, a reference to anything else, or an expression with no branch
     reaching one of these is reported. A boundary the component does not control is
     one its caller cannot set and a reviewer cannot trace.
  3. A CALL PASSES THE BOUNDARY ON. A local module whose roles read a boundary input
     creates them unbounded unless its caller sets that input, so every call to it
     sets each one, from the caller's own source by rule 2.
  4. EVERY REGISTRY MODULE IS CLASSIFIED. A registry source that neither
     REGISTRY_ROLES nor ROLELESS lists is reported: whether the call creates a role is
     unknown, and an unknown is not a pass. So is a role map the check cannot read
     entry by entry (an eks node-group map built by an expression, say).
  5. NO BLIND PASS. The scan must see at least MIN_MODULES modules that create roles
     and MIN_SITES role sites before it reports a pass, so a reader that stopped
     recognising them fails rather than passing over an empty tree.

`--self-test` runs the rules over planted trees: each accepted shape, each refused one,
each registry role switched on and off, and a self-test over a wrong case, which must
fail.
"""

from __future__ import annotations

import contextlib
import io
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

from _hcl import Item, Module, Place, attrs, callee_path, expression_end, items, load, registry_key, split_top

ROOT = Path(__file__).resolve().parent.parent

# Resource types that create an IAM principal, and the attribute that takes its boundary.
ROLE_RESOURCES = {
    "aws_iam_role": "permissions_boundary",
    "aws_iam_user": "permissions_boundary",
}

# A boundary input: a variable whose name ends in permissions_boundary or
# permissions_boundary_arn (cluster_permissions_boundary_arn and
# operator_permissions_boundary_arn included). Matched only where a boundary is the
# value, so a toggle such as create_permissions_boundary, read as a condition, is
# never taken for one.
BOUNDARY_INPUT = re.compile(r"(?:^|_)permissions_boundary(?:_arn)?$")


@dataclass(frozen=True)
class RegistryRole:
    """One IAM role a registry module can create.

    boundary  the input that takes the role's boundary. "m.*.x" is attribute x of every
              entry in the map input m, for a role the module creates per entry.
    when      the inputs whose setting makes the call create the role: any one tuple
              with every input in it set. ((),) means the role is created by default.
              An entry path "m.*.x" is set when any entry of m sets x.
    off       the input that, set to false, stops the role (inside each entry, for a
              per-entry role). "" when there is none.
    """

    what: str
    boundary: str
    when: tuple[tuple[str, ...], ...] = ((),)
    off: str = ""


# The IAM roles each registry module this tree calls can create, keyed by source
# without a version. Read from terraform-aws-modules/eks 21.30, rds-aurora 10.4, vpc 6.9
# and s3-bucket 5.18: each role resource's count, and the variable its
# permissions_boundary reads.
REGISTRY_ROLES: dict[str, list[RegistryRole]] = {
    "terraform-aws-modules/eks/aws": [
        RegistryRole("the cluster IAM role", "iam_role_permissions_boundary", off="create_iam_role"),
        RegistryRole("the EKS Auto Mode node role", "node_iam_role_permissions_boundary",
                     when=(("compute_config",), ("create_auto_mode_iam_resources",)),
                     off="create_node_iam_role"),
        RegistryRole("each managed node group's IAM role",
                     "eks_managed_node_groups.*.iam_role_permissions_boundary", off="create_iam_role"),
        RegistryRole("each self-managed node group's IAM role",
                     "self_managed_node_groups.*.iam_role_permissions_boundary", off="create_iam_role"),
        RegistryRole("each Fargate profile's IAM role",
                     "fargate_profiles.*.iam_role_permissions_boundary", off="create_iam_role"),
    ],
    "terraform-aws-modules/eks/aws//modules/karpenter": [
        RegistryRole("the controller role", "iam_role_permissions_boundary_arn", off="create_iam_role"),
        RegistryRole("the node role", "node_iam_role_permissions_boundary", off="create_node_iam_role"),
    ],
    "terraform-aws-modules/rds-aurora/aws": [
        RegistryRole("the enhanced-monitoring role", "iam_role_permissions_boundary",
                     when=(("cluster_monitoring_interval",), ("instances.*.monitoring_interval",)),
                     off="create_monitoring_role"),
    ],
    "terraform-aws-modules/vpc/aws": [
        RegistryRole("the flow-log delivery role", "vpc_flow_log_permissions_boundary",
                     when=(("enable_flow_log", "create_flow_log_cloudwatch_iam_role"),)),
    ],
    "terraform-aws-modules/s3-bucket/aws": [
        RegistryRole("each S3 Files file system's IAM role",
                     "file_systems.*.iam_role_permissions_boundary", off="create_iam_role"),
    ],
}

# Registry modules this tree calls that create no IAM role at any version it pins.
ROLELESS = {
    "terraform-aws-modules/kms/aws",
    "terraform-aws-modules/vpc/aws//modules/vpc-endpoints",
}

# Floors under what the scan must find before it reports a pass. Both sit below what
# the tree holds, so a component gaining or losing a role does not move them.
MIN_MODULES = 18
MIN_SITES = 40

# An input left at one of these is not set: the role it switches on is not created.
UNSET = {"null", "false", "0", "{}", "[]", '""'}


class Refused(Exception):
    """A boundary that does not resolve to one its component controls, or a call the
    check cannot read; offset, when given, is where in the file the cause sits."""

    def __init__(self, why: str, offset: int | None = None):
        super().__init__(why)
        self.offset = offset


@dataclass(frozen=True)
class Sources:
    """What a boundary expression can resolve to, across its branches."""

    inputs: frozenset[str] = frozenset()    # boundary inputs, by variable name
    created: frozenset[str] = frozenset()   # aws_iam_policy resources the module creates
    none: bool = False                      # a branch that attaches no boundary

    def __or__(self, other: Sources) -> Sources:
        return Sources(self.inputs | other.inputs, self.created | other.created, self.none or other.none)


@dataclass
class Finding:
    where: str
    site: str
    problem: str


@dataclass
class Scan:
    modules: dict[str, Module]
    findings: list[Finding] = field(default_factory=list)
    sites: list[str] = field(default_factory=list)
    reads: dict[str, frozenset[str]] = field(default_factory=dict)   # module -> boundary inputs its roles read
    creates: dict[str, bool] = field(default_factory=dict)            # module -> creates a role at any depth


# ---------------------------------------------------------------- expressions

VAR = re.compile(r"var\.([A-Za-z_][\w-]*)")
LOCAL = re.compile(r"local\.([A-Za-z_][\w-]*)")
POLICY_ARN = re.compile(r"aws_iam_policy\.([A-Za-z_][\w-]*)(?:\[(?:0|\*)\])?\.arn")


def unwrap(expr: str) -> str:
    """expr without surrounding whitespace and the parentheses that enclose all of it."""
    e = expr.strip()
    while e.startswith("(") and expression_end(e, 1, stop_at_newline=False) == len(e) - 1:
        e = e[1:-1].strip()
    return e


def conditional(expr: str) -> tuple[str, str] | None:
    """The two branches of `c ? a : b` at the top level of expr, or None."""
    head, *rest = split_top(expr, "?")
    if not rest:
        return None
    branches = split_top("?".join(rest), ":")
    if len(branches) < 2:
        return None
    return branches[0], ":".join(branches[1:])


def policies(mod: Module) -> dict[str, str]:
    return {name: body for rtype, name, body, _ in mod.resources if rtype == "aws_iam_policy"}


def built_arn(expr: str, mod: Module) -> str | None:
    """The aws_iam_policy whose ARN expr builds from the policy's own path and name.

    The partition and account are not checked: the module's own account is the only
    one a policy it creates lives in, and IAM refuses a boundary ARN naming no policy.
    """
    if not (expr.startswith('"arn:') and expr.endswith('"') and ":iam::" in expr):
        return None
    for name, body in policies(mod).items():
        a = attrs(body)
        if "name" not in a:
            continue
        path = a.get("path", '"/"')
        path_text = path[1:-1] if path.startswith('"') else "${" + path + "}"
        name_text = a["name"][1:-1] if a["name"].startswith('"') else "${" + a["name"] + "}"
        if expr.endswith(":policy" + path_text + name_text + '"'):
            return name
    return None


def resolve(expr: str, mod: Module, seen: frozenset[str] = frozenset()) -> Sources:
    """The boundary sources expr resolves to in mod, or Refused naming why it does not."""
    e = unwrap(expr)
    if e in ("null", '""'):
        return Sources(none=True)
    branches = conditional(e)
    if branches:
        return resolve(branches[0], mod, seen) | resolve(branches[1], mod, seen)
    m = VAR.fullmatch(e)
    if m:
        name = m.group(1)
        if name not in mod.variables:
            raise Refused(f"var.{name} is not declared in {mod.path}")
        if not BOUNDARY_INPUT.search(name):
            raise Refused(f"var.{name} is not a boundary input: a boundary input's name ends in "
                          f"permissions_boundary or permissions_boundary_arn")
        return Sources(inputs=frozenset({name}))
    m = LOCAL.fullmatch(e)
    if m:
        name = m.group(1)
        if name in seen:
            raise Refused(f"local.{name} refers to itself")
        if name not in mod.locals:
            raise Refused(f"local.{name} is not defined in {mod.path}")
        return resolve(mod.locals[name][0], mod, seen | {name})
    m = POLICY_ARN.fullmatch(e)
    if m:
        if m.group(1) not in policies(mod):
            raise Refused(f"aws_iam_policy.{m.group(1)} is not a policy {mod.path} creates")
        return Sources(created=frozenset({m.group(1)}))
    created = built_arn(e, mod)
    if created:
        return Sources(created=frozenset({created}))
    raise Refused(f"`{e}` is neither a boundary input, a policy {mod.path} creates, nor null")


def bounded(expr: str | None, mod: Module) -> tuple[Sources | None, str]:
    """(the sources, "") for an acceptable boundary expression, or (None, why not)."""
    if expr is None:
        return None, "no boundary is set, so the role is created without one"
    try:
        sources = resolve(expr, mod)
    except Refused as e:
        return None, str(e)
    if not (sources.inputs or sources.created):
        return None, f"`{expr.strip()}` attaches no boundary in any branch"
    return sources, ""


# ---------------------------------------------------------------- registry roles

FOR_KEYWORD = re.compile(r"for\s")
IF_CLAUSE = re.compile(r"\sif\s")


def arguments(body: str, base: int) -> dict[str, Item]:
    """The attributes at the top level of a block body, with offsets from base."""
    return {it.name: it for it in items(body, base) if it.kind == "attr"}


def object_entries(value: str, base: int = 0) -> dict[str, tuple[str, int]] | None:
    """Each entry of an object literal `{ k = {...} }`, as (its body, the body's offset),
    where value starts at base; None if value is not such a literal. A for-expression
    is not one, whatever its braces hold: for_template reads it."""
    if not (value.startswith("{") and value.endswith("}")) or FOR_KEYWORD.match(value[1:-1].strip()):
        return None
    out: dict[str, tuple[str, int]] = {}
    for it in items(value[1:-1], base + 1):
        if it.kind != "attr" or not (it.value.startswith("{") and it.value.endswith("}")):
            return None
        out[it.name] = (it.value[1:-1], it.inner + 1)
    return out


def for_template(value: str) -> str | None:
    """The body of the object literal that every entry of `{ for ... : k => { ... } }`
    takes, or None if value is not such a for-expression. An `if` clause filters the
    entries but changes none of them, so it is dropped. A grouping `...` is refused,
    since its entries are lists, and so is an entry object built by a for-expression
    of its own, whose attribute names are only known at plan."""
    if not (value.startswith("{") and value.endswith("}")):
        return None
    inner = value[1:-1].strip()
    if not FOR_KEYWORD.match(inner):
        return None
    _, *rest = split_top(inner, ":")
    pair = split_top(":".join(rest), "=>")
    if len(pair) != 2:
        return None
    template = unwrap(split_top(pair[1], IF_CLAUSE)[0])
    if not (template.startswith("{") and template.endswith("}")):
        return None
    body = template[1:-1]
    return None if FOR_KEYWORD.match(body.strip()) else body


def is_set(values: dict[str, str], path: str) -> bool | None:
    """Whether a call sets path to something that switches a role on; None if unreadable.

    A map path (`instances.*.monitoring_interval`) reads an object literal entry by
    entry, or a for-expression through the one object every entry takes."""
    if ".*." not in path:
        return path in values and values[path] not in UNSET
    head, attr = path.split(".*.", 1)
    if head not in values:
        return False
    entries = object_entries(values[head])
    if entries is not None:
        return any(attrs(body).get(attr, "null") not in UNSET for body, _ in entries.values())
    template = for_template(unwrap(values[head]))
    if template is None:
        return None
    return attrs(template).get(attr, "null") not in UNSET


def registry_sites(call_name: str, body: str, base: int, key: str) -> list[tuple[str, str | None, int]]:
    """(label, boundary expression or None, offset) for every role this call to key creates.

    The offset is the boundary argument's, or where it belongs when the call leaves it
    out. Raises Refused when the call's inputs cannot be read well enough to tell.
    """
    args = arguments(body, base)
    values = {name: it.value for name, it in args.items()}
    out: list[tuple[str, str | None, int]] = []
    for role in REGISTRY_ROLES[key]:
        if ".*." in role.boundary:
            head, attr = role.boundary.split(".*.", 1)
            if head not in args:
                continue
            entries = object_entries(args[head].value, args[head].inner)
            if entries is None:
                raise Refused(f"{head} is not an object literal, so {role.what} cannot be read "
                              f"entry by entry", args[head].offset)
            for entry, (entry_body, entry_at) in entries.items():
                entry_args = arguments(entry_body, entry_at)
                if role.off and role.off in entry_args and entry_args[role.off].value == "false":
                    continue
                it = entry_args.get(attr)
                out.append((f"module.{call_name}: {head}.{entry} ({role.what})",
                            it.value if it else None, it.offset if it else entry_at))
            continue
        made = False
        for conjunction in role.when:
            states = [is_set(values, path) for path in conjunction]
            if None in states:
                raise Refused(f"{', '.join(conjunction)} cannot be read, so whether the call creates "
                              f"{role.what} is unknown", base)
            if all(states):
                made = True
        if made and not (role.off and values.get(role.off) == "false"):
            it = args.get(role.boundary)
            out.append((f"module.{call_name} ({role.what})", it.value if it else None,
                        it.offset if it else base))
    return out


# ---------------------------------------------------------------- the walk

def analyse(scan: Scan, path: str) -> frozenset[str]:
    """The boundary inputs of the module at path that its roles read, at any depth.

    Records every role site it checks, and a finding for each one that breaks a rule,
    citing the boundary attribute's line, or the block's when the attribute is missing.
    Each module is analysed once.
    """
    if path in scan.reads:
        return scan.reads[path]
    scan.reads[path] = frozenset()   # a module never calls itself; this only stops a loop
    mod = scan.modules[path]
    reads: set[str] = set()
    creates = False

    def site(label: str, place: Place, offset: int, expr: str | None, owner: str = "") -> None:
        nonlocal creates
        creates = True
        scan.sites.append(label)
        sources, why = bounded(expr, mod)
        if sources is None:
            scan.findings.append(Finding(f"{place.rel}:{place.line(offset)}", label, why + owner))
        else:
            reads.update(sources.inputs)

    def refuse(place: Place, offset: int, label: str, why: str) -> None:
        scan.findings.append(Finding(f"{place.rel}:{place.line(offset)}", label, why))

    for rtype, name, body, place in mod.resources:
        attr = ROLE_RESOURCES.get(rtype)
        if attr:
            it = arguments(body, place.inner).get(attr)
            site(f"{rtype}.{name}", place, it.offset if it else place.inner, it.value if it else None)

    for name, source, body, place in mod.calls:
        callee = callee_path(path, source)
        if callee is not None:
            if callee not in scan.modules:
                refuse(place, place.inner, f"module.{name}",
                       f"{source} holds no module this check can read, so whether it creates a role "
                       f"is unknown")
                continue
            needed = analyse(scan, callee)
            if not scan.creates.get(callee):
                continue
            args = arguments(body, place.inner)
            for input_name in sorted(needed):
                it = args.get(input_name)
                site(f"module.{name}.{input_name}", place, it.offset if it else place.inner,
                     it.value if it else None, f" ({callee} creates roles that read {input_name})")
            continue
        key = registry_key(source)
        if key in ROLELESS:
            continue
        if key not in REGISTRY_ROLES:
            refuse(place, place.inner, f"module.{name}",
                   f"{source} is a registry module neither REGISTRY_ROLES nor ROLELESS lists, so "
                   f"whether it creates a role is unknown")
            continue
        try:
            made = registry_sites(name, body, place.inner, key)
        except Refused as e:
            refuse(place, e.offset if e.offset is not None else place.inner, f"module.{name}", str(e))
            continue
        for label, expr, offset in made:
            site(label, place, offset, expr)

    scan.reads[path] = frozenset(reads)
    scan.creates[path] = creates
    return scan.reads[path]


def check(root_dir: Path = ROOT, min_modules: int = MIN_MODULES, min_sites: int = MIN_SITES) -> int:
    scan = Scan(load(root_dir))
    for path in sorted(scan.modules):
        analyse(scan, path)
    if scan.findings:
        print("IAM roles that can be created without a permissions boundary their component "
              "controls:\n", file=sys.stderr)
        for f in scan.findings:
            print(f"  {f.where}\n      {f.site}\n      {f.problem}", file=sys.stderr)
        print("\nGive every role a boundary from the component's boundary input "
              "(permissions_boundary_arn, through local.permissions_boundary), or from a boundary "
              "policy the component creates, and pass that input on to every module whose roles "
              "read one.", file=sys.stderr)
        return 1
    creating = sorted(p for p, made in scan.creates.items() if made)
    if len(creating) < min_modules:
        print(f"::error::found {len(creating)} module(s) that create a role, expected at least "
              f"{min_modules}. The scan stopped recognising them and refuses to report a pass.")
        return 1
    if len(scan.sites) < min_sites:
        print(f"::error::checked {len(scan.sites)} role site(s), expected at least {min_sites}. The "
              f"scan stopped recognising them and refuses to report a pass.")
        return 1
    print(f"✓ every one of {len(scan.sites)} IAM role site(s) in {len(creating)} module(s) carries a "
          f"permissions boundary its component controls")
    return 0


# ---------------------------------------------------------------- self-test

BOUNDARY_VAR = """\
variable "permissions_boundary_arn" {
  type    = string
  default = ""
}
locals {
  permissions_boundary = var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : null
}
"""

ROLE = """\
resource "aws_iam_role" "this" {{
  name               = "r"
  assume_role_policy = "{{}}"
{boundary}}}
"""

CHILD = """\
variable "permissions_boundary" {
  type    = string
  default = null
}
resource "aws_iam_role" "this" {
  name                 = "child"
  assume_role_policy   = "{}"
  permissions_boundary = var.permissions_boundary
}
"""

OWN_POLICY = """\
resource "aws_iam_policy" "boundary" {
  name   = var.boundary_name
  policy = "{}"
}
variable "boundary_name" {
  type    = string
  default = "ceiling"
}
"""


def role(boundary: str | None) -> str:
    return ROLE.format(boundary="" if boundary is None else f"  permissions_boundary = {boundary}\n")


def tree(main: str, extra: dict[str, str] | None = None) -> dict[str, str]:
    files = {"components/aws/app/main.tf": main}
    files.update(extra or {})
    return files


def call(source: str, args: str = "") -> str:
    return f'module "m" {{\n  source = "{source}"\n{args}}}\n'


def eks(args: str) -> str:
    return call("terraform-aws-modules/eks/aws", args)


CASES: list[tuple[str, dict[str, str], int, str]] = [
    # ---- rule 2: what a role's boundary may resolve to
    ("a role bounded by the component's input, through the canonical local",
     tree(BOUNDARY_VAR + role("local.permissions_boundary")), 0, "carries a permissions boundary"),
    ("a role bounded by a prefixed boundary input",
     tree('variable "cluster_permissions_boundary_arn" {\n  type = string\n}\n'
          + role("var.cluster_permissions_boundary_arn")), 0, "carries a permissions boundary"),
    ("a role bounded by a policy its component creates",
     tree(OWN_POLICY + role("aws_iam_policy.boundary.arn")), 0, "carries a permissions boundary"),
    ("a role bounded by a counted policy its component creates, behind a toggle",
     tree(OWN_POLICY.replace('resource "aws_iam_policy" "boundary" {',
                             'resource "aws_iam_policy" "boundary" {\n  count  = var.on ? 1 : 0')
          + 'variable "on" {\n  type = bool\n}\n'
          + role("var.on ? aws_iam_policy.boundary[0].arn : null")), 0, "carries a permissions boundary"),
    ("a role bounded by an ARN its component builds from its own policy's name",
     tree(OWN_POLICY + 'locals {\n  built = "arn:${var.p}:iam::${var.a}:policy/${var.boundary_name}"\n}\n'
          'variable "p" {\n  type = string\n}\nvariable "a" {\n  type = string\n}\n'
          + role("local.built")), 0, "carries a permissions boundary"),
    ("a role bounded by an ARN built from its own policy's name and path",
     tree(OWN_POLICY.replace('  name   = var.boundary_name', '  name   = var.boundary_name\n  path   = local.path')
          + 'locals {\n  path  = "/fleet/"\n  built = "arn:aws:iam::1:policy${local.path}${var.boundary_name}"\n}\n'
          + role("local.built")), 0, "carries a permissions boundary"),
    ("a role bounded by the input or its own policy, by a parenthesised conditional",
     tree(BOUNDARY_VAR + OWN_POLICY + 'variable "own" {\n  type = bool\n}\n'
          + role("(var.own ? aws_iam_policy.boundary.arn : local.permissions_boundary)")),
     0, "carries a permissions boundary"),
    ("a role with no boundary",
     tree(BOUNDARY_VAR + role(None)), 1, "no boundary is set"),
    ("a role with a literal boundary ARN",
     tree(role('"arn:aws:iam::123456789012:policy/ceiling"')), 1, "is neither a boundary input"),
    ("a role bounded by null alone",
     tree(role("null")), 1, "attaches no boundary in any branch"),
    ("a role bounded by a variable that is not a boundary input",
     tree('variable "policy_arn" {\n  type = string\n}\n' + role("var.policy_arn")), 1,
     "is not a boundary input"),
    ("a role bounded by an undeclared variable",
     tree(role("var.permissions_boundary_arn")), 1, "is not declared"),
    ("a role bounded by an undefined local",
     tree(role("local.permissions_boundary")), 1, "is not defined"),
    ("a role bounded by a local that refers to itself",
     tree('locals {\n  b = local.b\n}\n' + role("local.b")), 1, "refers to itself"),
    ("a role bounded by a policy its component does not create",
     tree(role("aws_iam_policy.elsewhere.arn")), 1, "is not a policy"),
    ("a role bounded by an ARN that names no policy its component creates",
     tree(OWN_POLICY + role('"arn:aws:iam::1:policy/${var.other}"') + 'variable "other" {\n  type = string\n}\n'),
     1, "is neither a boundary input"),
    ("a role whose conditional has a branch that is no boundary source",
     tree(BOUNDARY_VAR + 'variable "x" {\n  type = string\n}\n'
          + role('var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : var.x')),
     1, "var.x is not a boundary input"),
    ("a refused boundary is cited at its own line",
     tree(BOUNDARY_VAR + role('"arn:aws:iam::123456789012:policy/ceiling"')), 1, "app/main.tf:11\n"),
    ("a missing boundary is cited at its role's block",
     tree(BOUNDARY_VAR + role(None)), 1, "app/main.tf:8\n"),
    ("an IAM user with no boundary",
     tree('resource "aws_iam_user" "u" {\n  name = "u"\n}\n'), 1, "aws_iam_user.u"),
    # ---- rule 3: a call passes the boundary on
    ("a call that passes the boundary to a module whose role reads it",
     tree(BOUNDARY_VAR + call("../../../modules/aws/child", "  permissions_boundary = local.permissions_boundary\n"),
          {"modules/aws/child/main.tf": CHILD}), 0, "carries a permissions boundary"),
    ("a call that does not pass the boundary to a module whose role reads it",
     tree(BOUNDARY_VAR + call("../../../modules/aws/child"), {"modules/aws/child/main.tf": CHILD}),
     1, "creates roles that read permissions_boundary"),
    ("a call that passes the boundary from a source its caller does not control",
     tree(call("../../../modules/aws/child", '  permissions_boundary = "arn:aws:iam::1:policy/x"\n'),
          {"modules/aws/child/main.tf": CHILD}), 1, "is neither a boundary input"),
    ("a call two levels up passes the boundary through a middle module",
     tree(BOUNDARY_VAR + call("./modules/mid", "  permissions_boundary = local.permissions_boundary\n"),
          {"components/aws/app/modules/mid/main.tf":
           'variable "permissions_boundary" {\n  type = string\n}\n'
           + call("../../../../../modules/aws/child", "  permissions_boundary = var.permissions_boundary\n"),
           "modules/aws/child/main.tf": CHILD}), 0, "carries a permissions boundary"),
    ("a call two levels up that drops the boundary the middle module passes on",
     tree(call("./modules/mid"),
          {"components/aws/app/modules/mid/main.tf":
           'variable "permissions_boundary" {\n  type = string\n}\n'
           + call("../../../../../modules/aws/child", "  permissions_boundary = var.permissions_boundary\n"),
           "modules/aws/child/main.tf": CHILD}), 1, "creates roles that read permissions_boundary"),
    ("a call to a module that creates roles under its own policy needs no boundary",
     tree(call("../../../modules/aws/own"), {"modules/aws/own/main.tf": OWN_POLICY + role("aws_iam_policy.boundary.arn")}),
     0, "carries a permissions boundary"),
    ("a call into a directory holding no module",
     tree(call("../../../modules/aws/missing")), 1, "holds no module this check can read"),
    ("a call that passes an empty boundary in one branch, the way adopt mode does",
     tree('variable "mode" {\n  type = string\n}\nvariable "cluster_permissions_boundary_arn" {\n  type = string\n}\n'
          + call("../../../modules/aws/child",
                 '  permissions_boundary = var.mode == "adopt" ? "" : var.cluster_permissions_boundary_arn\n'),
          {"modules/aws/child/main.tf": CHILD}), 0, "carries a permissions boundary"),
    # ---- rule 4: registry modules
    ("the eks cluster role, bounded",
     tree(BOUNDARY_VAR + eks("  iam_role_permissions_boundary = local.permissions_boundary\n")), 0,
     "carries a permissions boundary"),
    ("the eks cluster role, unbounded",
     tree(eks("")), 1, "the cluster IAM role"),
    ("the eks cluster role, switched off",
     tree(eks("  create_iam_role = false\n")), 0, "carries a permissions boundary"),
    ("an eks node group's role, unbounded",
     tree(BOUNDARY_VAR + eks("  iam_role_permissions_boundary = local.permissions_boundary\n"
                             "  eks_managed_node_groups = {\n    system = {\n      name = \"s\"\n    }\n  }\n")),
     1, "eks_managed_node_groups.system"),
    ("an eks node group's role, bounded",
     tree(BOUNDARY_VAR + eks("  iam_role_permissions_boundary = local.permissions_boundary\n"
                             "  eks_managed_node_groups = {\n    system = {\n"
                             "      iam_role_permissions_boundary = local.permissions_boundary\n    }\n  }\n")),
     0, "carries a permissions boundary"),
    ("an eks node group whose role is switched off",
     tree(BOUNDARY_VAR + eks("  iam_role_permissions_boundary = local.permissions_boundary\n"
                             "  eks_managed_node_groups = {\n    system = {\n      create_iam_role = false\n    }\n  }\n")),
     0, "carries a permissions boundary"),
    ("an eks node-group map built by an expression",
     tree(BOUNDARY_VAR + 'variable "groups" {\n  type = any\n}\n'
          + eks("  iam_role_permissions_boundary = local.permissions_boundary\n"
                "  eks_managed_node_groups = var.groups\n")), 1, "is not an object literal"),
    ("the EKS Auto Mode node role, unbounded once compute_config is set",
     tree(BOUNDARY_VAR + eks("  iam_role_permissions_boundary = local.permissions_boundary\n"
                             "  compute_config = {\n    enabled = true\n  }\n")), 1, "the EKS Auto Mode node role"),
    ("both karpenter roles, bounded",
     tree(BOUNDARY_VAR + call("terraform-aws-modules/eks/aws//modules/karpenter",
                              "  iam_role_permissions_boundary_arn  = local.permissions_boundary\n"
                              "  node_iam_role_permissions_boundary = local.permissions_boundary\n")),
     0, "carries a permissions boundary"),
    ("the karpenter node role, unbounded",
     tree(BOUNDARY_VAR + call("terraform-aws-modules/eks/aws//modules/karpenter",
                              "  iam_role_permissions_boundary_arn = local.permissions_boundary\n")),
     1, "the node role"),
    ("an aurora cluster with no enhanced monitoring creates no role",
     tree(call("terraform-aws-modules/rds-aurora/aws", "  engine = \"aurora-postgresql\"\n")), 0,
     "carries a permissions boundary"),
    ("an aurora cluster with enhanced monitoring and no boundary",
     tree(call("terraform-aws-modules/rds-aurora/aws", "  cluster_monitoring_interval = 60\n")), 1,
     "the enhanced-monitoring role"),
    ("an aurora instance with enhanced monitoring and no boundary",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = {\n    one = {\n      monitoring_interval = 30\n    }\n  }\n")), 1,
     "the enhanced-monitoring role"),
    ("an aurora cluster whose monitoring interval is zero creates no role",
     tree(call("terraform-aws-modules/rds-aurora/aws", "  cluster_monitoring_interval = 0\n")), 0,
     "carries a permissions boundary"),
    ("an aurora instance map built by a for-expression, with no enhanced monitoring, creates no role",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = {\n    for key, zone in var.zones :\n"
               "    key => { availability_zone = zone }\n  }\n")), 0,
     "carries a permissions boundary"),
    ("an aurora instance map built by a for-expression that switches enhanced monitoring on",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = { for key, zone in var.zones : key => { monitoring_interval = 30 } }\n")), 1,
     "the enhanced-monitoring role"),
    ("an aurora instance map whose for-expression filters, and still switches monitoring on",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = { for key, zone in var.zones : key => { monitoring_interval = 30 } if zone != \"\" }\n")),
     1, "the enhanced-monitoring role"),
    ("an aurora instance map whose for-expression entries are not object literals",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = { for key, spec in var.instances : key => spec }\n")), 1, "cannot be read"),
    ("an aurora instance map whose for-expression groups its entries",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = { for key, zone in var.zones : key => { availability_zone = zone }... }\n")), 1,
     "cannot be read"),
    ("an aurora instance map whose entries are objects built by for-expressions of their own",
     tree(call("terraform-aws-modules/rds-aurora/aws",
               "  instances = { for key, spec in var.instances : key => { for name, value in spec : name => value } }\n")),
     1, "cannot be read"),
    ("an aurora instance map that is an object but no for-expression",
     tree(call("terraform-aws-modules/rds-aurora/aws", "  instances = { one = var.one }\n")), 1,
     "cannot be read"),
    ("an aurora instance map whose for-expression has no key arrow",
     tree(call("terraform-aws-modules/rds-aurora/aws", "  instances = { for zone in var.zones : zone }\n")), 1,
     "cannot be read"),
    ("an aurora instance map read from a variable",
     tree(call("terraform-aws-modules/rds-aurora/aws", "  instances = var.instances\n")), 1, "cannot be read"),
    ("a vpc flow-log role, unbounded",
     tree(call("terraform-aws-modules/vpc/aws", "  enable_flow_log = true\n"
                                                 "  create_flow_log_cloudwatch_iam_role = true\n")), 1,
     "the flow-log delivery role"),
    ("a vpc flow log with no role the module creates",
     tree(call("terraform-aws-modules/vpc/aws", "  enable_flow_log = true\n")), 0, "carries a permissions boundary"),
    ("an S3 Files file system's role, unbounded",
     tree(call("terraform-aws-modules/s3-bucket/aws", "  file_systems = {\n    fs = {\n      create = true\n    }\n  }\n")),
     1, "file_systems.fs"),
    ("a registry module that creates no role",
     tree(call("terraform-aws-modules/kms/aws")), 0, "carries a permissions boundary"),
    ("a registry module neither table lists",
     tree(call("terraform-aws-modules/iam/aws//modules/iam-role")), 1, "neither REGISTRY_ROLES nor ROLELESS"),
    # ---- rule 5
    ("too few modules that create roles",
     tree(BOUNDARY_VAR + role("local.permissions_boundary")), 1, "expected at least 2"),
    ("too few role sites",
     tree(BOUNDARY_VAR + role("local.permissions_boundary")), 1, "expected at least 9"),
]

# The floors each case runs under; the rule-5 cases set one above what their tree holds.
FLOORS = {"too few modules that create roles": (2, 0), "too few role sites": (0, 9)}


def fixture(files: dict[str, str]) -> tempfile.TemporaryDirectory:
    tmp = tempfile.TemporaryDirectory(prefix="role-boundaries-self-test-")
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


def self_test(cases: list[tuple[str, dict[str, str], int, str]] = CASES, meta: bool = True) -> int:
    failures = []
    for name, files, want, says in cases:
        min_modules, min_sites = FLOORS.get(name, (0, 0))
        with fixture(files) as tmp:
            status, output = run(check, Path(tmp), min_modules, min_sites)
        if status != want or says not in output:
            failures.append(f"{name}: exit {status}, wanted {want} with {says!r}\n"
                            + "".join(f"      {line}\n" for line in output.splitlines()[-6:]))
    if meta:
        # A self-test over a case it gets wrong must fail, or it proves nothing.
        wrong = [("a role with no boundary, expected to pass", tree(BOUNDARY_VAR + role(None)), 0,
                  "carries a permissions boundary")]
        if run(self_test, wrong, False)[0] == 0:
            failures.append("a self-test whose case expects an unbounded role to pass did not fail")
    if failures:
        print("check-role-boundaries.py --self-test FAILED:")
        for f in failures:
            print("  - " + f)
        return 1
    print(f"check-role-boundaries.py --self-test: {len(cases)} case(s) behave as the rules say, and a "
          f"self-test over a wrong case fails.")
    return 0


def cli(args: list[str]) -> int:
    if not args:
        return check()
    if args == ["--self-test"]:
        return self_test()
    print("usage: check-role-boundaries.py [--self-test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
