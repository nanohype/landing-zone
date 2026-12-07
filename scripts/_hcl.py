"""Shared HCL text views for the gates under scripts/.

Not a gate: the filename is outside the `check-*` glob that `task gates`, CI and
the positive-control floor discover, so this file is imported and never run.

WHY A SHARED HELPER

A gate reading HCL needs the same view its consumer has. OpenTofu does not see
comments, so a gate that reads raw text can count a commented-out declaration as
present — a fail-open where the gate reports agreement between two sets that do
not agree. Every gate needing that view needs the same three cases handled
(`#`, `//`, `/* */`), and a per-gate copy is a place for one of them to be
missed.

WHY IT MUST BE QUOTE-AWARE

`/*` and `//` both occur inside ordinary HCL strings — `arn:aws:s3:::bucket/*`
and any `https://` URL. A stripper that scans for the tokens without tracking
string state deletes live policy from the middle of a resource, and the gate
then reports on a document the author never wrote. In this tree 23 files contain
`/*` only inside a string, against 3 that contain a real block comment, so the
naive reading is wrong far more often than it is right.

HEREDOCS

`#` inside a heredoc is data, not a comment — a policy document or an embedded
script carries hashes that mean something. The scan tracks heredoc bodies and
leaves them alone, so a gate reading a resource does not lose an attribute
because the value above it embedded a shell comment.

WHAT IT DOES NOT DO

It does not give a view for reading comments. A gate whose vocabulary IS a
comment — a waiver, an annotation — must read those from the raw text. The two
views answer different questions and one call cannot serve both; a gate needing
both reads the raw text for its annotations and the blanked text for the code
they annotate.
"""

from __future__ import annotations

import re
import subprocess
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath

_HEREDOC = re.compile(r"<<[-~]?(?P<tag>[A-Za-z_][A-Za-z0-9_]*)[ \t]*\r?\n")


def _terminator(text: str, start: int, tag: str) -> int:
    """Offset just past the line that closes this heredoc, or end of text.

    A heredoc with no terminator is malformed HCL that OpenTofu rejects outright;
    consuming to the end keeps the scan from treating the remainder as code and
    reporting on a document that does not parse anyway.
    """
    for m in re.finditer(rf"^[ \t]*{re.escape(tag)}[ \t]*$", text[start:], re.M):
        return start + m.end()
    return len(text)


def blank_comments(text: str) -> str:
    """Blank every HCL comment interior, preserving length and line breaks.

    Length and line breaks are preserved so a byte offset into the result maps
    to the same line in the file — a gate reporting a line number after
    stripping would otherwise cite a line that drifted by the number of
    comments above it.

    The scan carries a CONTEXT STACK rather than a single in-string flag,
    because HCL nests the two states inside each other. A template
    interpolation opens a fresh expression context INSIDE a string, and that
    expression can contain its own strings:

        arn = "${var.prefix}${var.env == "prod" ? "/*" : "/staging"}"

    Counting every quote as a delimiter inverts the string/code polarity at the
    first nested quote. With an odd number of them the scan believes it is in
    code where it is in a string, and the `/*` above then opens a block comment
    that runs to end of file — the rest of the document is blanked and every
    gate reading it sees a nearly empty tree while reporting a pass.
    """
    out: list[str] = []
    # Each frame is (kind, brace_depth). kind is "code" or "str".
    stack: list[list] = [["code", 0]]
    i = 0
    n = len(text)

    while i < n:
        c = text[i]
        kind = stack[-1][0]

        if kind == "str":
            if c == "\\" and i + 1 < n:
                out.append(text[i : i + 2])
                i += 2
                continue
            # `$${` and `%%{` are escaped literals, not interpolation openers.
            if text.startswith("$${", i) or text.startswith("%%{", i):
                out.append(text[i : i + 3])
                i += 3
                continue
            if text.startswith("${", i) or text.startswith("%{", i):
                stack.append(["code", 0])
                out.append(text[i : i + 2])
                i += 2
                continue
            if c == '"':
                stack.pop()
                out.append(c)
                i += 1
                continue
            out.append(c)
            i += 1
            continue

        # kind == "code": top level, or inside an interpolation.
        if c == '"':
            stack.append(["str", 0])
            out.append(c)
            i += 1
            continue
        if c == "{":
            stack[-1][1] += 1
            out.append(c)
            i += 1
            continue
        if c == "}":
            if stack[-1][1] > 0:
                stack[-1][1] -= 1
            elif len(stack) > 1:
                # Closes the interpolation; the enclosing string resumes.
                stack.pop()
            out.append(c)
            i += 1
            continue
        if text.startswith("<<", i):
            # A heredoc body is data. Copy it through verbatim to its
            # terminator so an embedded `#` — a shell comment in a user-data
            # script, a comment inside a policy document — is not read as an
            # HCL comment.
            m = _HEREDOC.match(text, i)
            if m:
                end = _terminator(text, m.end(), m.group("tag"))
                out.append(text[i:end])
                i = end
                continue
        if c == "#" or text.startswith("//", i):
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if text.startswith("/*", i):
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            for j in range(i, end):
                out.append("\n" if text[j] == "\n" else " ")
            i = end
            continue
        out.append(c)
        i += 1

    return "".join(out)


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
