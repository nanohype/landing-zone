#!/usr/bin/env python3
"""Every IAM and S3 name the tree composes fits AWS's limit for every input a validation accepts.

WHY THIS EXISTS

AWS refuses an IAM role name over 64 characters and an S3 bucket name over 63,
and it refuses them at apply. `tofu validate` does not check the length of a
name a module composes, and neither does a plan against mock providers. So a
variable with no length bound accepts a value that breaks every name built from
it, and nothing says so until an apply fails partway, with the resources ahead
of it already created.

The bound belongs on the input: a `length()` validation on every variable that
builds such a name. It can bound the variable alone, `length(var.cluster_name)
<= 12`, or the composed name itself, which is exact when two inputs share one
limit:

    length("${var.environment}-druid-${k}-000000000000-deepstorage") <= 63

This gate holds the tree to that.

WHAT IT ASSERTS

Every name site, in every root (each components/aws/<name> and fleet/aws/<name>
directory, a component a fleet root also calls included), and in every local
module a root calls, through the arguments of that call:

  - `name` or `name_prefix` of an aws_iam_role or aws_iam_user: 64, or 38 for a
    prefix, since the provider appends 26 characters;
  - `name` or `name_prefix` of an aws_iam_policy or aws_iam_instance_profile:
    128, or 102;
  - `bucket` or `bucket_prefix` of an aws_s3_bucket: 63, or 37;
  - a name input of a registry module, listed in REGISTRY_INPUTS with the limit
    of the name the module builds from it.

Each site is resolved, through locals and for-expressions, and through the call
that reached its module, to literal characters plus terms: a root variable, the
keys of a map, a field of a collection's elements. An account id is 12
characters. The terms are bounded by the root's validations: each
`length(<expr>) <= N` in a validation condition says that the terms of <expr>
sum to at most N less its literal characters. A site passes when the cheapest
cover of its terms by those constraints, plus its literal characters, is within
its limit.

A called module's validation counts for its caller only where the caller passes
one of its own variables through unchanged (`cluster_name = var.cluster_name`):
the validation then checks that very value, at plan time. It never counts for a
value the caller composes. workload-identity can hold role_name to 64, but a
component that passes it "${var.cluster_name}-..." still has cluster_name
bounded where it enters, or this gate fails that component.

It also holds every wired input. Where an envcommon file fills a root's input
from another root's output (`cluster_name = dependency.cluster.outputs.cluster_name`),
each length constraint the consumer states over that input must hold for every
value the producer's own validations let the output take. Otherwise the producer
applies, and its consumer refuses the name at its own plan, with the producer's
resources already built. The output is resolved as a name site is. An input
live/root.hcl passes every leaf keeps its term, since a producer and the consumer
beside it receive the same value. Any other consumer input counts as empty.

It fails a site that can exceed its limit, a term no constraint bounds, and an
expression it cannot resolve.

WHAT IT DOES NOT READ

  - A condition containing `||` bounds nothing: while its other side holds, the
    length goes unchecked.
  - A constraint inside a for-expression with an `if` filter bounds only terms
    reached through the same filter, compared as text with the loop variable
    normalised.
  - Names a registry module composes internally from inputs REGISTRY_INPUTS does
    not list.
  - A function call: apart from FIXED_LENGTH values, a site built through one is
    reported as unresolvable rather than passed.
  - A dependency whose config_path does not end in the producing leaf's
    directory, which is named for its component.

Exit 0 = every name fits. Exit 1 = a name that can exceed its limit, an
unbounded or unresolvable term, a wired input its producer does not hold, or a
scan that found too few sites or wired inputs to report a pass. Exit 2 = usage.
"""

from __future__ import annotations

import contextlib
import io
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field, replace
from pathlib import Path, PurePosixPath

from _hcl import _HEREDOC, _terminator, blank_comments

ROOT = Path(__file__).resolve().parent.parent

# Resource attributes that name an IAM or S3 object, with AWS's limit.
RESOURCE_SITES = {
    "aws_iam_role": {"name": 64, "name_prefix": 38},
    "aws_iam_user": {"name": 64},
    "aws_iam_policy": {"name": 128, "name_prefix": 102},
    "aws_iam_instance_profile": {"name": 128, "name_prefix": 102},
    "aws_s3_bucket": {"bucket": 63, "bucket_prefix": 37},
}

# Name inputs of the registry modules this tree calls, keyed by source without a
# version, as terraform-aws-modules/eks v21 and s3-bucket v5 build names from
# them. Each entry is (input path, limit, the name the module builds). An input
# path `a.*.b` is attribute b of every entry in the map a.
REGISTRY_INPUTS = {
    "terraform-aws-modules/s3-bucket/aws": [
        ("bucket", 63, "the bucket's name"),
    ],
    "terraform-aws-modules/eks/aws": [
        ("name", 29, "the cluster IAM role, a name_prefix of <name>-cluster- held to 38"),
        ("eks_managed_node_groups.*.name", 22,
         "each node group's IAM role, a name_prefix of <name>-eks-node-group- held to 38"),
    ],
    "terraform-aws-modules/eks/aws//modules/karpenter": [
        ("node_iam_role_name", 64, "the node IAM role's name, with node_iam_role_use_name_prefix = false"),
    ],
}
# The karpenter node role takes the input as a prefix (and appends "-") unless
# told not to, which leaves 37 characters.
PREFIX_SWITCHES = {("terraform-aws-modules/eks/aws//modules/karpenter", "node_iam_role_name"):
                   ("node_iam_role_use_name_prefix", 37)}

# Registry module outputs that are one of the call's own inputs.
REGISTRY_OUTPUTS = {("terraform-aws-modules/eks/aws", "cluster_name"): "name"}

# Values of a fixed length wherever they appear.
FIXED_LENGTH = {
    re.compile(r"data\.aws_caller_identity\.\w+\.account_id"): 12,
}

# Floors under what the scan must find before it reports a pass, since a scan
# that recognises nothing passes vacuously. Both sit below what the tree holds.
MIN_ROOTS = 30
MIN_SITES = 60
MIN_WIRES = 2


class Unresolvable(Exception):
    pass


# ---------------------------------------------------------------- HCL text views

def _skip_heredoc(text: str, i: int) -> int | None:
    m = _HEREDOC.match(text, i)
    return _terminator(text, m.end(), m.group("tag")) if m else None


def expression_end(text: str, i: int, stop_at_newline: bool = True) -> int:
    """Index just past the expression that starts at i: a newline (or the
    bracket that closes an enclosing block) at depth 0, outside any string."""
    stack: list[list] = [["code", 0]]
    n = len(text)
    while i < n:
        c = text[i]
        kind, depth = stack[-1]
        if kind == "str":
            if c == "\\":
                i += 2
                continue
            if text.startswith("$${", i) or text.startswith("%%{", i):
                i += 3
                continue
            if text.startswith("${", i) or text.startswith("%{", i):
                stack.append(["code", 0])
                i += 2
                continue
            if c == '"':
                stack.pop()
            i += 1
            continue
        if c == '"':
            stack.append(["str", 0])
        elif c in "([{":
            stack[-1][1] += 1
        elif c in ")]}":
            if depth > 0:
                stack[-1][1] -= 1
            elif len(stack) > 1:
                stack.pop()
            else:
                return i
        elif c == "\n" and stop_at_newline and len(stack) == 1 and depth == 0:
            return i
        elif c == "<" and text.startswith("<<", i):
            end = _skip_heredoc(text, i)
            if end is not None:
                i = end
                continue
        i += 1
    return n


def split_top(text: str, sep) -> list[str]:
    """`text` split at each `sep` (a string, or a compiled pattern) outside
    brackets and strings."""
    parts, start, i = [], 0, 0
    stack: list[list] = [["code", 0]]
    while i < len(text):
        c = text[i]
        kind, depth = stack[-1]
        if kind == "str":
            if c == "\\":
                i += 2
                continue
            if text.startswith("${", i):
                stack.append(["code", 0])
                i += 2
                continue
            if c == '"':
                stack.pop()
            i += 1
            continue
        if c == '"':
            stack.append(["str", 0])
        elif c in "([{":
            stack[-1][1] += 1
        elif c in ")]}":
            if depth > 0:
                stack[-1][1] -= 1
            elif len(stack) > 1:
                stack.pop()
        elif depth == 0 and len(stack) == 1:
            m = sep.match(text, i) if isinstance(sep, re.Pattern) else None
            if m or (isinstance(sep, str) and text.startswith(sep, i)):
                parts.append(text[start:i])
                start = m.end() if m else i + len(sep)
                i = start
                continue
        i += 1
    parts.append(text[start:])
    return parts


ITEM_ATTR = re.compile(r"[ \t]*([A-Za-z_][\w-]*)[ \t]*=(?!=)[ \t]*")
ITEM_BLOCK = re.compile(r'[ \t]*([A-Za-z_][\w-]*)((?:[ \t]+"[^"\n]*")*)[ \t]*\{')


@dataclass
class Item:
    kind: str          # "attr" or "block"
    name: str
    value: str         # an attribute's expression, or a block's body
    offset: int        # of the item, into the text the items were read from
    labels: tuple = ()
    inner: int = 0     # of the value, into the same text


def items(body: str, base: int = 0) -> list[Item]:
    """The attributes and nested blocks at the top level of a block body."""
    out: list[Item] = []
    i, n = 0, len(body)
    while i < n:
        if body[i] in " \t\n,":
            i += 1
            continue
        m = ITEM_BLOCK.match(body, i)
        if m:
            close = expression_end(body, m.end(), stop_at_newline=False)
            labels = tuple(re.findall(r'"([^"]*)"', m.group(2)))
            out.append(Item("block", m.group(1), body[m.end():close], base + i, labels, base + m.end()))
            i = close + 1
            continue
        m = ITEM_ATTR.match(body, i)
        if m:
            end = expression_end(body, m.end())
            out.append(Item("attr", m.group(1), body[m.end():end].strip(), base + i, (), base + m.end()))
            i = end
            continue
        nl = body.find("\n", i)
        i = n if nl < 0 else nl + 1
    return out


def attrs(body: str) -> dict[str, str]:
    return {it.name: it.value for it in items(body) if it.kind == "attr"}


# ---------------------------------------------------------------- the module model

@dataclass(frozen=True)
class Place:
    """Where a block sits: its file, the file's comment-blanked text, and the
    offset of the block's body in that text."""
    rel: str
    text: str
    inner: int

    def line(self, offset: int) -> int:
        return self.text.count("\n", 0, offset) + 1


@dataclass
class Module:
    path: str                                   # repository-relative directory
    variables: dict[str, tuple[str, list[tuple[str, str]]]] = field(default_factory=dict)  # name -> (file:line, [(condition, file:line)])
    locals: dict[str, tuple[str, str]] = field(default_factory=dict)           # name -> (expression, file:line)
    resources: list[tuple[str, str, str, Place]] = field(default_factory=list)  # (type, name, body, place)
    calls: list[tuple[str, str, str, Place]] = field(default_factory=list)      # (name, source, body, place)
    outputs: dict[str, tuple[str, str]] = field(default_factory=dict)            # name -> (value, file:line)


def load(root: Path) -> dict[str, Module]:
    listed = subprocess.run(
        ["git", "-C", str(root), "ls-files", "components/*.tf", "modules/*.tf", "fleet/*.tf"],
        capture_output=True, text=True, check=True, timeout=60).stdout.split()
    modules: dict[str, Module] = {}
    for rel in sorted(listed):
        if "/tests/" in rel or "/.terraform/" in rel:
            continue
        directory = str(PurePosixPath(rel).parent)
        mod = modules.setdefault(directory, Module(directory))
        text = blank_comments((root / rel).read_text())
        for top in items(text):
            if top.kind != "block":
                continue
            where = f"{rel}:{text[:top.offset].count(chr(10)) + 1}"
            if top.name == "variable" and top.labels:
                conditions = [(c.value, f"{rel}:{text[:c.offset].count(chr(10)) + 1}")
                              for v in items(top.value, top.inner) if v.kind == "block" and v.name == "validation"
                              for c in items(v.value, v.inner) if c.kind == "attr" and c.name == "condition"]
                mod.variables[top.labels[0]] = (where, conditions)
            elif top.name == "output" and top.labels:
                mod.outputs[top.labels[0]] = (attrs(top.value).get("value", ""), where)
            elif top.name == "locals":
                for it in items(top.value, top.inner):
                    if it.kind == "attr":
                        mod.locals[it.name] = (it.value, f"{rel}:{text[:it.offset].count(chr(10)) + 1}")
            elif top.name == "resource" and len(top.labels) == 2:
                mod.resources.append((top.labels[0], top.labels[1], top.value, Place(rel, text, top.inner)))
            elif top.name == "module" and top.labels:
                source = attrs(top.value).get("source", "").strip('"')
                mod.calls.append((top.labels[0], source, top.value, Place(rel, text, top.inner)))
    return modules


def callee_path(caller: str, source: str) -> str | None:
    if not source.startswith(("./", "../")):
        return None
    parts: list[str] = []
    for seg in PurePosixPath(caller, source).parts:
        if seg == "..":
            if parts:
                parts.pop()
        elif seg != ".":
            parts.append(seg)
    return "/".join(parts)


def registry_key(source: str) -> str:
    return re.sub(r"^registry\.(?:opentofu|terraform)\.io/", "", source)


# ---------------------------------------------------------------- shapes and terms

@dataclass(frozen=True)
class Shape:
    """A string's length: literal characters plus the terms whose lengths add."""
    const: int
    terms: tuple = ()

    def __add__(self, other: Shape) -> Shape:
        return Shape(self.const + other.const, self.terms + other.terms)


EMPTY = Shape(0)


@dataclass(frozen=True)
class Ref:
    """A collection or object: a path rooted at a root variable."""
    path: str


@dataclass
class Context:
    """Where an expression is read: its module, the call that reached it, and the
    loop and each bindings in force."""
    modules: dict[str, Module]
    module: Module
    caller: Context | None = None
    arguments: dict[str, str] = field(default_factory=dict)
    loops: dict[str, object] = field(default_factory=dict)   # name -> Shape or Ref
    each: object = None                                     # a Coll for each.key / each.value
    depth: int = 0
    trail: tuple = ()                                       # the calls that reached this module

    def nested(self, **changes) -> Context:
        ctx = replace(self, **{"loops": dict(self.loops), "depth": self.depth + 1, **changes})
        if ctx.depth > 40:
            raise Unresolvable("the expression refers to itself")
        return ctx


@dataclass(frozen=True)
class Coll:
    """What iterating a collection yields: the shape of a key, and an element."""
    key: Shape | None
    elem: object      # Ref, or Shape for a collection of strings


REF = re.compile(r"[A-Za-z_][\w-]*(?:\.[A-Za-z_][\w-]*|\[\d+\])*")
FOR_HEAD = re.compile(r"\s*for\s+([A-Za-z_]\w*)(?:\s*,\s*([A-Za-z_]\w*))?\s+in\s+")
IF_FILTER = re.compile(r"\s+if\s+")


def normalise(text: str, loop_var: str) -> str:
    return re.sub(r"\s+", " ", re.sub(rf"\b{re.escape(loop_var)}\b", "@", text)).strip()


def parse_for(expr: str):
    """(open bracket, key var, value var, source, key expr, value expr, condition)
    for a for-expression, or None."""
    expr = expr.strip()
    if not expr or expr[0] not in "[{" or expression_end(expr, 1, False) != len(expr) - 1:
        return None
    inner = expr[1:-1]
    m = FOR_HEAD.match(inner)
    if not m:
        return None
    rest = inner[m.end():]
    head = split_top(rest, ":")
    if len(head) < 2:
        return None
    source, body = head[0].strip(), ":".join(head[1:])
    condition = None
    top = split_top(body, IF_FILTER)
    if len(top) > 1:
        body, condition = " if ".join(top[:-1]), top[-1].strip()
    first, second = m.group(1), m.group(2)
    key_var, value_var = (first, second) if second else (None, first)
    key_expr, value_expr = None, body.strip()
    if expr[0] == "{":
        kv = split_top(body, "=>")
        if len(kv) != 2:
            return None
        key_expr, value_expr = kv[0].strip(), kv[1].strip()
    return expr[0], key_var, value_var, source, key_expr, value_expr, condition


def variable_value(name: str, ctx: Context):
    """A module variable: its caller's argument, or the root variable itself."""
    if name not in ctx.module.variables:
        raise Unresolvable(f"var.{name} is not declared in {ctx.module.path}")
    if ctx.caller is None:
        return Ref(f"var.{name}")
    if name not in ctx.arguments:
        return ("default", name)
    return ("argument", ctx.arguments[name], ctx.caller)


def resolve_ref(expr: str, ctx: Context) -> object:
    """A reference expression as a Ref or Shape, following variables to the root."""
    expr = expr.strip()
    while expr.startswith("(") and expression_end(expr, 1, False) == len(expr) - 1:
        expr = expr[1:-1].strip()
    if not REF.fullmatch(expr):
        index = re.fullmatch(r"(local\.[A-Za-z_]\w*)\[.+\]", expr, re.S)
        if index:
            coll = collection(index.group(1), ctx)
            return coll.elem
        raise Unresolvable(f"`{expr}` is not a reference this gate resolves")
    for pattern, length in FIXED_LENGTH.items():
        if pattern.fullmatch(expr):
            return Shape(length)
    parts = expr.split(".")
    head = parts[0]
    if head == "var":
        target = variable_value(parts[1], ctx)
        if isinstance(target, Ref):
            return extend(target, parts[2:])
        if target[0] == "default":
            raise Unresolvable(f"var.{parts[1]} takes its default in {ctx.module.path}, "
                               f"which no length validation at the root bounds")
        _, argument, caller = target
        return extend(resolve_any(argument, caller), parts[2:])
    if head == "local":
        name = parts[1]
        if name not in ctx.module.locals:
            raise Unresolvable(f"local.{name} is not defined in {ctx.module.path}")
        expression, _ = ctx.module.locals[name]
        return extend(resolve_any(expression, ctx.nested(loops={}, each=None)), parts[2:])
    if head == "each":
        if not isinstance(ctx.each, Coll):
            raise Unresolvable("each is used where no for_each binds it")
        if parts[1:] == ["key"]:
            if ctx.each.key is None:
                raise Unresolvable("each.key iterates a collection with no key this gate bounds")
            return ctx.each.key
        if parts[1] == "value":
            return extend(ctx.each.elem, parts[2:])
    if head in ctx.loops:
        return extend(ctx.loops[head], parts[1:])
    if head == "module" and len(parts) >= 3:
        for name, source, body, _ in ctx.module.calls:
            if name == parts[1]:
                input_name = REGISTRY_OUTPUTS.get((registry_key(source), parts[2]))
                if input_name and input_name in attrs(body):
                    return resolve_any(attrs(body)[input_name], ctx)
        raise Unresolvable(f"`{expr}` is a module output this gate cannot follow")
    raise Unresolvable(f"`{expr}` is not a reference this gate resolves")


def extend(value: object, attrs_: list[str]) -> object:
    if not attrs_:
        return value
    if isinstance(value, Ref):
        return Ref(value.path + "".join(f".{a}" if not a.startswith("[") else a for a in attrs_))
    raise Unresolvable(f"an attribute of a string ({'.'.join(attrs_)}) has no length this gate knows")


def as_shape(value: object) -> Shape:
    if isinstance(value, Shape):
        return value
    if isinstance(value, Ref):
        return Shape(0, (value.path,))
    raise Unresolvable("a collection is used where a string is")


def resolve_any(expr: str, ctx: Context) -> object:
    expr = expr.strip()
    if expr.startswith('"') and template_whole(expr):
        return template(expr, ctx)
    return resolve_ref(expr, ctx)


@dataclass
class _Frame:
    """One level of template_whole's scan: a string or an interpolation, and how
    many brackets are open inside it."""
    kind: str
    brackets: int = 0


def template_whole(expr: str) -> bool:
    """Whether `expr` is exactly one quoted template."""
    i, stack = 1, [_Frame("str")]
    while i < len(expr):
        c = expr[i]
        kind = stack[-1].kind
        if kind == "str":
            if c == "\\":
                i += 2
                continue
            if expr.startswith("${", i):
                stack.append(_Frame("code"))
                i += 2
                continue
            if c == '"':
                stack.pop()
                return not stack and i == len(expr) - 1
            i += 1
            continue
        if c == '"':
            stack.append(_Frame("str"))
        elif c in "([{":
            stack[-1].brackets += 1
        elif c in ")]}":
            if stack[-1].brackets:
                stack[-1].brackets -= 1
            else:
                stack.pop()
        i += 1
    return False


def template(expr: str, ctx: Context) -> Shape:
    """A quoted template: its literal characters and its interpolations."""
    body = expr[1:-1]
    shape, i = EMPTY, 0
    while i < len(body):
        if body.startswith("%{", i):
            raise Unresolvable("a template directive (%{...}) has no length this gate knows")
        if body.startswith("$${", i):
            shape += Shape(2)
            i += 3
            continue
        if body.startswith("${", i):
            end = expression_end(body, i + 2, False)
            shape += as_shape(resolve_any(body[i + 2:end], ctx))
            i = end + 1
            continue
        if body[i] == "\\":
            i += 2
        else:
            i += 1
        shape += Shape(1)
    return shape


def collection(expr: str, ctx: Context) -> Coll:
    """What iterating `expr` yields."""
    expr = expr.strip()
    keys = re.fullmatch(r"keys\((.+)\)", expr, re.S)
    if keys:
        inner = collection(keys.group(1), ctx)
        if inner.key is None:
            raise Unresolvable(f"`{expr}` takes the keys of a collection with none")
        return Coll(None, inner.key)
    if expr.startswith("local."):
        name = expr.split(".")[1]
        if name in ctx.module.locals and parse_for(ctx.module.locals[name][0]):
            return for_collection(ctx.module.locals[name][0], ctx.nested(loops={}, each=None))
    if parse_for(expr):
        return for_collection(expr, ctx)
    value = resolve_ref(expr, ctx)
    if isinstance(value, Coll):
        return value
    if isinstance(value, Ref):
        return Coll(Shape(0, (f"keys({value.path})",)), Ref(f"each({value.path})"))
    raise Unresolvable(f"`{expr}` is iterated, and this gate cannot tell what it yields")


def for_collection(expr: str, ctx: Context) -> Coll:
    """The keys and elements a for-expression produces."""
    _, key_var, value_var, source, key_expr, value_expr, condition = parse_for(expr)
    inner = ctx.nested(loops=bind(key_var, value_var, source, condition, ctx))
    key = as_shape(resolve_any(key_expr, inner)) if key_expr else None
    elem = resolve_any(value_expr, inner)
    return Coll(key, elem)


def bind(key_var, value_var, source, condition, ctx: Context) -> dict:
    loops = dict(ctx.loops)
    coll = collection(source, ctx)
    elem = coll.elem
    if condition and isinstance(elem, Ref):
        elem = Ref(f"{elem.path}|{normalise(condition, value_var)}")
    if key_var:
        if coll.key is None:
            raise Unresolvable(f"`for {key_var}, {value_var} in {source}` iterates a list, "
                               f"whose index has no name length")
        loops[key_var] = coll.key
    loops[value_var] = elem
    return loops


def for_each_coll(body: str, ctx: Context) -> Coll | None:
    expr = attrs(body).get("for_each")
    return collection(expr, ctx) if expr else None


# ---------------------------------------------------------------- constraints

LENGTH = re.compile(r"\blength\(")
# A whole-string regex of one character class repeated {m} or {m,n} times, such
# as ^[A-Za-z0-9+=,.@_-]{1,128}$ or ^[0-9]{12}$, bounds the length to n or m.
WHOLE_REGEX = re.compile(
    r'can\(regex\("\^(?:\[[^\]"]+\]|\\\\d)\{(?P<min>\d+)(?:,(?P<max>\d+))?\}\$",\s*(?P<var>var\.\w+)\)\)')


def constraints(module: Module, modules: dict[str, Module],
                ctx: Context | None = None) -> list[tuple[tuple, int, str]]:
    """(terms, bound, where) for every length constraint a module's validations
    state, read in `ctx` (the module's own, for a root)."""
    out = []
    ctx = ctx or Context(modules, module)
    for name, (_, conditions) in module.variables.items():
        for condition, where in conditions:
            if "||" in condition:
                continue
            loops = loop_bindings(condition, ctx)
            for m in LENGTH.finditer(condition):
                close = expression_end(condition, m.end(), False)
                argument = condition[m.end():close]
                rest = condition[close + 1:]
                op = re.match(r"\s*(<=|<|==)\s*(\d+)", rest)
                if not op:
                    continue
                bound = int(op.group(2)) - (1 if op.group(1) == "<" else 0)
                try:
                    shape = as_shape(resolve_any(argument, ctx.nested(loops=loops)))
                except Unresolvable:
                    continue
                if shape.terms:
                    out.append((shape.terms, bound - shape.const, f"{where} (var.{name})"))
            for m in WHOLE_REGEX.finditer(condition):
                try:
                    shape = as_shape(resolve_any(m.group("var"), ctx))
                except Unresolvable:
                    continue
                if shape.terms:
                    longest = int(m.group("max") or m.group("min"))
                    out.append((shape.terms, longest - shape.const, f"{where} (var.{name})"))
    return out


def loop_bindings(condition: str, ctx: Context) -> dict:
    """The loop variables of every for-expression in a condition, outermost first."""
    loops: dict = {}
    for m in re.finditer(r"[\[{]\s*for\s", condition):
        start = m.start()
        close = expression_end(condition, start + 1, False)
        parsed = parse_for(condition[start:close + 1])
        if not parsed:
            continue
        _, key_var, value_var, source, _, _, cond = parsed
        try:
            loops = bind(key_var, value_var, source, cond, ctx.nested(loops=loops))
        except Unresolvable:
            continue
    return loops


def cheapest(terms: tuple, bounds: list[tuple[tuple, int, str]]):
    """The least sum of constraint bounds that covers every term, with the first
    term no constraint covers when there is none."""
    remaining = sorted(terms)
    if not remaining:
        return 0, None
    first = remaining[0]
    best, missing = None, first
    for cover, bound, _ in bounds:
        if first not in cover:
            continue
        left = list(remaining)
        for term in set(cover):
            if term in left:
                left.remove(term)
        rest, gap = cheapest(tuple(left), bounds)
        if gap is None and (best is None or bound + rest < best):
            best, missing = bound + rest, None
        elif best is None:
            missing = gap
    return (best, None) if best is not None else (None, missing)


# ---------------------------------------------------------------- sites

@dataclass
class Finding:
    where: str
    site: str
    problem: str


ROOT_DIR = re.compile(r"(?:components|fleet)/aws/[^/]+")


def roots(modules: dict[str, Module]) -> list[Module]:
    """Every component and fleet root. A component a fleet root also calls is
    still a root: its own leaves deploy it with its own inputs."""
    return [m for path, m in sorted(modules.items()) if ROOT_DIR.fullmatch(path)]


def check_site(label: str, limit: int, expr: str, ctx: Context, bounds, findings, counted):
    counted.append(label)
    try:
        shape = as_shape(resolve_any(expr, ctx))
    except Unresolvable as e:
        findings.append(Finding(label, expr, f"cannot be resolved: {e}"))
        return
    total, missing = cheapest(shape.terms, bounds)
    if missing is not None:
        findings.append(Finding(label, expr, f"{missing} has no length() validation bounding it "
                                             f"at the root"))
    elif shape.const + total > limit:
        findings.append(Finding(label, expr, f"can reach {shape.const + total} characters, "
                                             f"above the limit of {limit}"))


def via(root: Module, ctx: Context) -> str:
    return " → ".join((root.path,) + ctx.trail)


def passed_through(ctx: Context, callee: Module, arguments: dict[str, str], each) -> list:
    """The callee's length constraints over the variables its caller passes
    through unchanged, as constraints on the root's terms."""
    plain = {k: v for k, v in arguments.items() if re.fullmatch(r"var\.[A-Za-z_]\w*", v.strip())}
    inner = Context(ctx.modules, callee, ctx.nested(each=each, loops={}), plain, trail=ctx.trail)
    return constraints(callee, ctx.modules, inner)


def walk(ctx: Context, root: Module, bounds, findings, counted):
    mod = ctx.module
    for rtype, rname, body, place in mod.resources:
        if rtype not in RESOURCE_SITES:
            continue
        try:
            each = for_each_coll(body, ctx)
        except Unresolvable as e:
            findings.append(Finding(f"{place.rel}:{place.line(place.inner)} {rtype}.{rname}", "for_each",
                                    f"cannot be resolved: {e}"))
            continue
        for it in items(body, place.inner):
            if it.kind == "attr" and it.name in RESOURCE_SITES[rtype]:
                check_site(f"{place.rel}:{place.line(it.offset)} {rtype}.{rname}.{it.name} "
                           f"(via {via(root, ctx)})", RESOURCE_SITES[rtype][it.name], it.value,
                           ctx.nested(each=each, loops={}), bounds, findings, counted)
    for name, source, body, place in mod.calls:
        call_items = {it.name: it for it in items(body, place.inner) if it.kind == "attr"}
        call_attrs = {k: it.value for k, it in call_items.items()}
        try:
            each = for_each_coll(body, ctx)
        except Unresolvable as e:
            findings.append(Finding(f"{place.rel}:{place.line(place.inner)} module.{name}", "for_each",
                                    f"cannot be resolved: {e}"))
            continue
        target = callee_path(mod.path, source)
        if target is not None:
            if target in ctx.modules:
                arguments = {k: v for k, v in call_attrs.items()
                             if k not in ("source", "version", "for_each", "count", "providers", "depends_on")}
                callee = ctx.modules[target]
                walk(Context(ctx.modules, callee, ctx.nested(each=each, loops={}),
                             arguments, trail=ctx.trail + (f"module.{name}",)),
                     root, bounds + passed_through(ctx, callee, arguments, each), findings, counted)
            continue
        key = registry_key(source)
        for path, limit, what in REGISTRY_INPUTS.get(key, []):
            switch = PREFIX_SWITCHES.get((key, path))
            if switch and call_attrs.get(switch[0], "").strip() != "false":
                limit = switch[1]
            label = f"module.{name}.{path} (via {via(root, ctx)}; {what})"
            if ".*." in path:
                outer, inner = path.split(".*.")
                held = call_items.get(outer)
                if held and held.value.startswith("{"):
                    for entry in items(held.value[1:-1], held.inner + 1):
                        if entry.kind == "attr" and entry.value.startswith("{"):
                            nested = {e.name: e for e in items(entry.value[1:-1], entry.inner + 1)
                                      if e.kind == "attr"}.get(inner)
                            if nested:
                                check_site(f"{place.rel}:{place.line(nested.offset)} {label} [{entry.name}]",
                                           limit, nested.value, ctx.nested(each=each, loops={}),
                                           bounds, findings, counted)
            elif path in call_items:
                held = call_items[path]
                check_site(f"{place.rel}:{place.line(held.offset)} {label}", limit, held.value,
                           ctx.nested(each=each, loops={}), bounds, findings, counted)


def check(root_dir: Path = ROOT, min_roots: int = MIN_ROOTS, min_sites: int = MIN_SITES,
          min_wires: int = MIN_WIRES) -> int:
    modules = load(root_dir)
    found_roots = roots(modules)
    if len(found_roots) < min_roots:
        print(f"::error::found {len(found_roots)} root module(s), expected at least {min_roots}. "
              f"The scan did not see the tree and refuses to report a pass.")
        return 1
    findings: list[Finding] = []
    counted: list[str] = []
    for root in found_roots:
        bounds = constraints(root, modules)
        walk(Context(modules, root), root, bounds, findings, counted)
    wired: list[str] = []
    check_wires(wires(root_dir), modules, shared_inputs(root_dir), findings, wired)
    if findings:
        print("IAM and S3 names that can exceed AWS's limit, or that no validation bounds:\n",
              file=sys.stderr)
        for f in findings:
            print(f"  {f.where}\n      {f.site}\n      {f.problem}", file=sys.stderr)
        print("\nBound every variable that builds the name with a length() validation where it "
              "enters the root, either alone (length(var.x) <= N) or as the composed name "
              "(length(\"${var.x}-suffix\") <= 64), so the longest name fits. Where another root "
              "takes the output as an input, bound the producing root's variables within what the "
              "consumer's validation accepts, so the producer refuses the name first.", file=sys.stderr)
        return 1
    if len(counted) < min_sites:
        print(f"::error::checked {len(counted)} name site(s), expected at least {min_sites}. The "
              f"scan stopped recognising them and refuses to report a pass.")
        return 1
    if len(wired) < min_wires:
        print(f"::error::checked {len(wired)} wired input(s), expected at least {min_wires}. The "
              f"scan stopped reading {ENVCOMMON} and refuses to report a pass.")
        return 1
    print(f"✓ every one of {len(counted)} IAM and S3 name site(s) in {len(found_roots)} root "
          f"module(s) fits its limit for every input the validations accept, and each of "
          f"{len(wired)} wired input(s) holds every value its producing root accepts")
    return 0


# ---------------------------------------------------------------- wired inputs

ENVCOMMON = "live/_envcommon/aws"
WIRE = re.compile(r"dependency\.(?P<dep>[A-Za-z_][\w-]*)\.outputs\.(?P<output>[A-Za-z_]\w*)")


@dataclass(frozen=True)
class Wire:
    """An input an envcommon file fills from another root's output."""
    consumer: str   # the consuming root, components/aws/<name>
    variable: str
    producer: str   # the producing root
    output: str
    where: str      # the envcommon line that wires it


def git_files(root_dir: Path, pattern: str) -> list[str]:
    return subprocess.run(["git", "-C", str(root_dir), "ls-files", pattern],
                          capture_output=True, text=True, check=True, timeout=60).stdout.split()


def shared_inputs(root_dir: Path) -> set[str]:
    """The inputs live/root.hcl passes every leaf. A producer and the consumer
    beside it in one environment directory receive each with the same value."""
    rel = "live/root.hcl"
    if rel not in git_files(root_dir, rel):
        return set()
    for top in items(blank_comments((root_dir / rel).read_text())):
        if top.kind == "attr" and top.name == "inputs" and top.value.startswith("{"):
            return {it.name for it in items(top.value[1:-1]) if it.kind == "attr"}
    return set()


def wires(root_dir: Path) -> list[Wire]:
    """Every `<input> = dependency.<d>.outputs.<output>` in an envcommon file. A
    dependency's config_path names a sibling leaf, and a leaf's directory is named
    for its component, so the path's last segment names the producing root."""
    out = []
    for rel in sorted(git_files(root_dir, f"{ENVCOMMON}/*.hcl")):
        text = blank_comments((root_dir / rel).read_text())
        tops = items(text)
        producers = {top.labels[0]: PurePosixPath(attrs(top.value).get("config_path", "").strip('"')).name
                     for top in tops if top.kind == "block" and top.name == "dependency" and top.labels}
        for top in tops:
            if top.kind != "attr" or top.name != "inputs" or not top.value.startswith("{"):
                continue
            for it in items(top.value[1:-1], top.inner + 1):
                m = WIRE.fullmatch(it.value) if it.kind == "attr" else None
                if m and producers.get(m.group("dep")):
                    out.append(Wire(f"components/aws/{PurePosixPath(rel).stem}", it.name,
                                    f"components/aws/{producers[m.group('dep')]}", m.group("output"),
                                    f"{rel}:{text[:it.offset].count(chr(10)) + 1}"))
    return out


def check_wires(wired: list[Wire], modules: dict[str, Module], shared: set[str],
                findings: list[Finding], counted: list[str]) -> None:
    """Each consumer constraint over a wired input must hold for every value the
    producer's own validations let its output take. Where it does not, the
    producer applies a name its consumer then refuses at its own plan, after the
    producer's resources are built."""
    for w in wired:
        consumer, producer = modules.get(w.consumer), modules.get(w.producer)
        if consumer is None or w.variable not in consumer.variables:
            continue
        term = f"var.{w.variable}"
        reaching = [c for c in constraints(consumer, modules) if term in c[0]]
        if not reaching:
            continue
        label = f"{w.where} {w.consumer} var.{w.variable} = {w.producer} output.{w.output}"
        if producer is None or w.output not in producer.outputs:
            findings.append(Finding(label, w.output, f"{w.producer} declares no output {w.output} this "
                                                     f"gate can read"))
            continue
        value, _ = producer.outputs[w.output]
        try:
            shape = as_shape(resolve_any(value, Context(modules, producer)))
        except Unresolvable as e:
            findings.append(Finding(label, value, f"cannot be resolved: {e}"))
            continue
        bounds = constraints(producer, modules)
        counted.append(label)
        for terms, budget, where in reaching:
            # The output takes the input's place, once per use. An input root.hcl
            # also passes the producer keeps its term, since both receive the same
            # value. Any other consumer input counts as empty: the producer can be
            # held only to what the consumer refuses whatever else it is given.
            uses = terms.count(term)
            others = tuple(t for t in terms if t != term and t.startswith("var.") and t[4:] in shared)
            total, missing = cheapest(shape.terms * uses + others, bounds)
            if missing is not None:
                findings.append(Finding(label, value, f"{missing} has no length() validation in "
                                                      f"{w.producer} keeping {w.output} within {where}"))
            elif shape.const * uses + total > budget:
                findings.append(Finding(label, value, f"{w.producer}'s validations let it reach "
                                                      f"{shape.const * uses + total} characters, and {where} "
                                                      f"allows {budget}"))


# ---------------------------------------------------------------- self-test

ROLE_ROOT = """\
variable "cluster_name" {
  type = string
  validation {
    condition     = length(var.cluster_name) <= 20
    error_message = "x"
  }
}
locals {
  prefix = "${var.cluster_name}-svc"
}
resource "aws_iam_role" "this" {
  name = "${local.prefix}-controller"
}
"""


def root_files(main: str, extra: dict[str, str] | None = None) -> dict[str, str]:
    files = {f"components/aws/c{i}/main.tf": 'variable "x" {\n  type = string\n}\n' for i in range(3)}
    files["components/aws/app/main.tf"] = main
    files.update(extra or {})
    return files


TENANT_PARENT = """\
variable "environment" {
  type = string
}
variable "tenants" {
  type = map(object({ datastores = list(object({ name = string, kind = string })) }))
  validation {
    condition     = alltrue(flatten([for tk, tv in var.tenants : [for d in tv.datastores : length("${var.environment}-${tk}-${d.name}-000000000000") <= 63 if d.kind == "objectStore"]]))
    error_message = "x"
  }
}
data "aws_caller_identity" "current" {}
module "tenant" {
  source      = "./modules/tenant"
  for_each    = var.tenants
  environment = var.environment
  tenant_id   = each.key
  account_id  = data.aws_caller_identity.current.account_id
  datastores  = each.value.datastores
}
"""
TENANT_CHILD = """\
variable "environment" {
  type = string
}
variable "tenant_id" {
  type = string
}
variable "account_id" {
  type = string
}
variable "datastores" {
  type = list(object({ name = string, kind = string }))
}
locals {
  prefix        = "${var.environment}-${var.tenant_id}"
  object_stores = { for d in var.datastores : d.name => d if d.kind == "objectStore" }
  buckets = {
    for name, d in local.object_stores : name => "${local.prefix}-${name}-${var.account_id}"
  }
}
resource "aws_s3_bucket" "store" {
  for_each = local.object_stores
  bucket   = local.buckets[each.key]
}
"""
SHARED_ROLE = """\
variable "role_name" {
  type = string
  validation {
    condition     = length(var.role_name) <= 64
    error_message = "x"
  }
}
resource "aws_iam_role" "this" {
  name = var.role_name
}
"""

PRODUCER = """\
variable "environment" {
  type = string
  validation {
    condition     = length(var.environment) <= 15
    error_message = "x"
  }
}
variable "region" {
  type = string
}
variable "base" {
  type = string
  validation {
    condition     = length(var.base) <= 12
    error_message = "x"
  }
  validation {
    condition     = length("${var.environment}-${var.base}-${var.region}-artifacts") <= 40
    error_message = "x"
  }
}
locals {
  name = "${var.environment}-${var.base}"
}
output "cluster_name" {
  value = local.name
}
"""
PRODUCER_COMPOSED_BOUND = """\
  validation {
    condition     = length("${var.environment}-${var.base}-${var.region}-artifacts") <= 40
    error_message = "x"
  }
"""
CONSUMER = """\
variable "region" {
  type = string
}
variable "cluster_name" {
  type = string
  validation {
    condition     = length("${var.cluster_name}-${var.region}-artifacts") <= 40
    error_message = "x"
  }
}
resource "aws_s3_bucket" "b" {
  bucket = "${var.cluster_name}-${var.region}-artifacts"
}
"""
WIRING = {
    "live/root.hcl": 'locals {\n  region = "us-east-1"\n}\ninputs = {\n  region      = local.region\n'
                     '  environment = "development"\n}\n',
    "live/_envcommon/aws/app.hcl": 'dependency "cluster" {\n  config_path = "../cluster"\n}\n'
                                   'inputs = {\n  cluster_name = dependency.cluster.outputs.cluster_name\n}\n',
}


def wired_files(producer: str = PRODUCER, consumer: str = CONSUMER) -> dict[str, str]:
    return root_files(consumer, {"components/aws/cluster/main.tf": producer, **WIRING})


# (name, files, status, text the output holds)
CASES = [
    ("a role name its validation bounds", root_files(ROLE_ROOT), 0, "fits its limit"),
    ("a role name that can run past 64",
     root_files(ROLE_ROOT.replace("<= 20", "<= 50")), 1, "can reach 65 characters, above the limit of 64"),
    ("a variable no validation bounds",
     root_files(ROLE_ROOT.replace("length(var.cluster_name) <= 20", "var.cluster_name != \"\"")), 1,
     "var.cluster_name has no length() validation"),
    ("a bound behind ||",
     root_files(ROLE_ROOT.replace("length(var.cluster_name) <= 20",
                                  "var.cluster_name == \"x\" || length(var.cluster_name) <= 20")), 1,
     "var.cluster_name has no length() validation"),
    ("a bound in a comment",
     root_files(ROLE_ROOT.replace("condition     = length(var.cluster_name) <= 20",
                                  "condition     = true # length(var.cluster_name) <= 20")), 1,
     "var.cluster_name has no length() validation"),
    ("a composed bound over two variables",
     root_files('variable "env" {\n  type = string\n}\nvariable "app" {\n  type = string\n'
                '  validation {\n    condition     = length("${var.env}-${var.app}-reports") <= 63\n'
                '    error_message = "x"\n  }\n}\n'
                'resource "aws_s3_bucket" "b" {\n  bucket = "${var.env}-${var.app}-logs"\n}\n'), 0,
     "fits its limit"),
    ("an account id from the caller identity",
     root_files('data "aws_caller_identity" "current" {}\nlocals {\n'
                '  account_id = data.aws_caller_identity.current.account_id\n}\n'
                'resource "aws_s3_bucket" "b" {\n  bucket = "logs-${local.account_id}"\n}\n'), 0,
     "fits its limit"),
    ("a name prefix held to 38",
     root_files(ROLE_ROOT.replace('name = "${local.prefix}-controller"',
                                  'name_prefix = "${local.prefix}-controller-long-"')), 1,
     "can reach 41 characters, above the limit of 38"),
    ("a local module's role named by its caller",
     root_files('variable "cluster_name" {\n  type = string\n  validation {\n'
                '    condition     = length(var.cluster_name) <= 20\n    error_message = "x"\n  }\n}\n'
                'module "role" {\n  source    = "../../../modules/aws/role"\n'
                '  role_name = "${var.cluster_name}-external-dns"\n}\n',
                {"modules/aws/role/main.tf": SHARED_ROLE}), 0, "fits its limit"),
    ("a caller its module's own validation cannot vouch for",
     root_files('variable "cluster_name" {\n  type = string\n}\n'
                'module "role" {\n  source    = "../../../modules/aws/role"\n'
                '  role_name = "${var.cluster_name}-external-dns"\n}\n',
                {"modules/aws/role/main.tf": SHARED_ROLE}), 1,
     "var.cluster_name has no length() validation"),
    ("a tenant submodule's bucket under the parent's filtered bound",
     root_files(TENANT_PARENT, {"components/aws/app/modules/tenant/main.tf": TENANT_CHILD}), 0,
     "fits its limit"),
    ("a filter that does not match the site's",
     root_files(TENANT_PARENT.replace('if d.kind == "objectStore"', 'if d.kind == "cache"'),
                {"components/aws/app/modules/tenant/main.tf": TENANT_CHILD}), 1,
     "has no length() validation"),
    ("a registry bucket module's name",
     root_files('variable "env" {\n  type = string\n  validation {\n'
                '    condition     = length(var.env) <= 60\n    error_message = "x"\n  }\n}\n'
                'module "bucket" {\n  source = "terraform-aws-modules/s3-bucket/aws"\n'
                '  bucket = "${var.env}-velero"\n}\n'), 1, "can reach 67 characters, above the limit of 63"),
    ("a karpenter node role taken as a prefix",
     root_files('variable "env" {\n  type = string\n  validation {\n'
                '    condition     = length(var.env) <= 30\n    error_message = "x"\n  }\n}\n'
                'module "karpenter" {\n  source = "terraform-aws-modules/eks/aws//modules/karpenter"\n'
                '  node_iam_role_name = "${var.env}-karpenter-node"\n}\n'), 1,
     "above the limit of 37"),
    ("an eks node group's name",
     root_files('variable "env" {\n  type = string\n  validation {\n'
                '    condition     = length(var.env) <= 20\n    error_message = "x"\n  }\n}\n'
                'module "eks" {\n  source = "terraform-aws-modules/eks/aws"\n  name   = "x"\n'
                '  eks_managed_node_groups = {\n    system = {\n      name = "${var.env}-system"\n    }\n'
                '  }\n}\n'), 1, "can reach 27 characters, above the limit of 22"),
    ("a fleet root passing its variable through to a component that bounds it",
     root_files('variable "cluster_name" {\n  type = string\n}\n'
                'module "inner" {\n  source       = "../../../components/aws/inner"\n'
                '  cluster_name = var.cluster_name\n}\n',
                {"components/aws/inner/main.tf": ROLE_ROOT,
                 "fleet/aws/outer/main.tf": 'variable "cluster_name" {\n  type = string\n}\n'
                                            'module "inner" {\n  source       = "../../../components/aws/inner"\n'
                                            '  cluster_name = var.cluster_name\n}\n'}), 0, "fits its limit"),
    ("a whole-string regex that bounds the length",
     root_files('variable "n" {\n  type = string\n  validation {\n'
                '    condition     = can(regex("^[a-z0-9-]{1,40}$", var.n))\n    error_message = "x"\n  }\n}\n'
                'resource "aws_iam_role" "r" {\n  name = "${var.n}-runner"\n}\n'), 0, "fits its limit"),
    ("a whole-string regex too loose for the name",
     root_files('variable "n" {\n  type = string\n  validation {\n'
                '    condition     = can(regex("^[a-z0-9-]{1,60}$", var.n))\n    error_message = "x"\n  }\n}\n'
                'resource "aws_iam_role" "r" {\n  name = "${var.n}-runner"\n}\n'), 1,
     "can reach 67 characters, above the limit of 64"),
    ("a name built by a function",
     root_files('variable "env" {\n  type = string\n}\n'
                'resource "aws_iam_role" "r" {\n  name = lower(var.env)\n}\n'), 1, "cannot be resolved"),
    ("too few root modules", {"components/aws/app/main.tf": ROLE_ROOT}, 1, "refuses to report a pass"),
    ("a wired input its producer holds within the consumer's bound", wired_files(), 0,
     "each of 1 wired input(s) holds"),
    ("a producer whose bound is looser than its consumer's",
     wired_files(PRODUCER.replace('-artifacts") <= 40', '-artifacts") <= 45')), 1,
     "let it reach 34 characters, and components/aws/app/main.tf:7 (var.cluster_name) allows 29"),
    ("a producer that leaves an input root.hcl shares unbounded",
     wired_files(PRODUCER.replace(PRODUCER_COMPOSED_BOUND, "")), 1,
     "var.region has no length() validation in components/aws/cluster keeping cluster_name"),
    ("a wired output the gate cannot follow",
     wired_files(PRODUCER.replace("value = local.name", "value = lower(local.name)")), 1,
     "cannot be resolved"),
    ("a wired output the producer does not declare",
     wired_files(PRODUCER.replace('output "cluster_name"', 'output "other"')), 1,
     "declares no output cluster_name"),
    ("a consumer input of its own, counted as empty",
     wired_files(consumer=CONSUMER.replace('${var.cluster_name}-${var.region}-artifacts") <= 40',
                                           '${var.cluster_name}-${var.suffix}") <= 30')
                                  .replace('bucket = "${var.cluster_name}-${var.region}-artifacts"',
                                           'bucket = "${var.cluster_name}-${var.suffix}"')
                 + 'variable "suffix" {\n  type = string\n}\n'), 0, "each of 1 wired input(s) holds"),
    ("a wired input two consumer bounds reach, counted once",
     wired_files(consumer=CONSUMER.replace(
         '  validation {\n    condition     = length("${var.cluster_name}-${var.region}-artifacts")',
         '  validation {\n    condition     = length(var.cluster_name) <= 30\n    error_message = "x"\n  }\n'
         '  validation {\n    condition     = length("${var.cluster_name}-${var.region}-artifacts")')), 0,
     "each of 1 wired input(s) holds"),
    ("too few wired inputs", root_files(ROLE_ROOT), 1, "stopped reading live/_envcommon/aws"),
]


def fixture(files: dict[str, str]) -> tempfile.TemporaryDirectory:
    tmp = tempfile.TemporaryDirectory(prefix="name-lengths-self-test-")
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


def self_test(cases=tuple(CASES), meta: bool = True) -> int:
    failures = []
    for name, files, want, says in cases:
        with fixture(files) as tmp:
            min_roots = 4 if name == "too few root modules" else 1
            min_wires = 1 if name == "too few wired inputs" else 0
            status, output = run(check, Path(tmp), min_roots, 1, min_wires)
        if status != want or says not in output:
            failures.append(f"{name}: exit {status}, wanted {want} with {says!r}\n"
                            + "".join(f"      {line}\n" for line in output.splitlines()[-6:]))
    if meta:
        # A self-test over a case it gets wrong must fail, or it proves nothing.
        wrong = [(CASES[1][0], CASES[1][1], 0, "fits its limit")]
        if run(self_test, wrong, False)[0] == 0:
            failures.append("a self-test whose case expects an over-long role to pass did not fail")
    if failures:
        print("check-name-lengths.py --self-test FAILED:")
        for f in failures:
            print("  - " + f)
        return 1
    print(f"check-name-lengths.py --self-test: {len(cases)} case(s) behave as the rules say, and a "
          f"self-test over a wrong case fails.")
    return 0


def cli(args: list[str]) -> int:
    if not args:
        return check()
    if args == ["--self-test"]:
        return self_test()
    print("usage: check-name-lengths.py [--self-test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
