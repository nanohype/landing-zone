#!/usr/bin/env python3
"""Every move an OpenTofu module has made keeps its `moved` block.

WHY THIS EXISTS

A `moved` block is the only thing that carries an existing state across a
renamed address. Delete it, and the next plan against a state that still holds
the old address destroys that object and creates the new one empty. Nothing else
notices: `tofu validate` passes, a fresh plan has nothing to move, and no
`tofu test` can see it, because OpenTofu's test runs keep a separate state for
each module source, so no run can hold the old address while the module plans.

This repository is a template that forks apply on their own schedule, so a state
that holds an old address can outlive the rename here by any length of time. A
move's block stays.

WHAT IT CHECKS

MOVES records every move: the module directory, and the `from` and `to`
addresses. Each recorded move must have exactly that `moved` block in that
directory, and every `moved` block in a tracked .tf file under components/,
modules/ and fleet/ must be recorded. The first catches a deleted or rewritten
block. The second keeps the record whole, so the next move is added here, where
a reviewer sees it. A block inside a comment is not a block.

USAGE

  check-moved-blocks.py              check the tree
  check-moved-blocks.py --self-test  check the decisions against planted cases

Exit 0 = every recorded move keeps its block, and every block is recorded.
Exit 1 = a recorded move without its block, a block not recorded, or a scan that
found no .tf files. Exit 2 = no verdict: the tracked files could not be listed
or read.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple

CANNOT_RUN = 2
ROOT = Path(__file__).resolve().parent.parent
TREES = ("components", "modules", "fleet")


class Move(NamedTuple):
    directory: str
    source: str
    target: str


# Every move, in the module directory whose `moved` block carries it.
MOVES: tuple[Move, ...] = (
    # The platform AppProject, now one of the projects argocd-projects.tf declares.
    Move(
        "components/aws/cluster-bootstrap",
        "kubectl_manifest.platform_project",
        'kubectl_manifest.argocd_project["platform"]',
    ),
    # The paging subscription moved into modules/aws/alert-recipients.
    Move(
        "components/aws/observability",
        "aws_sns_topic_subscription.paging",
        "module.alert_recipients.aws_sns_topic_subscription.paging",
    ),
    Move(
        "components/aws/shared-observability",
        "aws_sns_topic_subscription.paging",
        "module.alert_recipients.aws_sns_topic_subscription.paging",
    ),
)

BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
LINE_COMMENT = re.compile(r"^\s*(?:#|//).*$", re.M)
MOVED = re.compile(r"^\s*moved\s*\{(?P<body>[^{}]*)\}", re.M)
# An address, up to whitespace or a trailing comment; a key in brackets may hold either.
ATTRIBUTE = re.compile(r"^\s*(?P<name>from|to)\s*=\s*(?P<value>(?:[^\s#/\[]|\[[^\]]*\])+)", re.M)


def blocks(path: str, text: str) -> list[Move]:
    """The `moved` blocks in one file, outside its comments."""
    live = LINE_COMMENT.sub("", BLOCK_COMMENT.sub("", text))
    found = []
    for block in MOVED.finditer(live):
        attributes = {m["name"]: m["value"] for m in ATTRIBUTE.finditer(block["body"])}
        found.append(
            Move(str(Path(path).parent), attributes.get("from", ""), attributes.get("to", ""))
        )
    return found


def findings(files: dict[str, str], moves: tuple[Move, ...]) -> list[str]:
    """Each recorded move without its block, then each block not recorded."""
    present = [move for path, text in sorted(files.items()) for move in blocks(path, text)]
    problems = [
        f"{m.directory}: no `moved` block carries {m.source} to {m.target}. Restore it: "
        f"a state that still holds {m.source} would plan its destroy."
        for m in moves
        if m not in present
    ]
    problems += [
        f"{m.directory}: a `moved` block from {m.source or '(none)'} to {m.target or '(none)'} "
        f"is not recorded in MOVES in {Path(__file__).name}. Record it, so the block is "
        f"held in place."
        for m in present
        if m not in moves
    ]
    return problems


def tracked_tf() -> list[str]:
    listed = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "--", *(f"{t}/**.tf" for t in TREES)],
        capture_output=True, text=True, check=True,
    ).stdout.split()
    return [p for p in listed if p.endswith(".tf")]


def main() -> int:
    try:
        paths = tracked_tf()
        files = {p: (ROOT / p).read_text() for p in paths}
    except (OSError, subprocess.CalledProcessError) as e:
        print(f"cannot run: {e}", file=sys.stderr)
        return CANNOT_RUN
    if not files:
        print(
            "FAIL: no tracked .tf files under components/, modules/ or fleet/. The scan "
            "could not see the tree; refusing to report a pass.",
            file=sys.stderr,
        )
        return 1
    problems = findings(files, MOVES)
    if problems:
        print("\n".join(problems), file=sys.stderr)
        return 1
    print(
        f"✓ every recorded move keeps its `moved` block ({len(MOVES)} move(s), "
        f"{len(files)} file(s) scanned)"
    )
    return 0


def self_test() -> int:
    block = 'moved {\n  from = a.old\n  to   = a.new["k"]\n}\n'
    move = Move("components/aws/x", "a.old", 'a.new["k"]')
    cases: list[tuple[str, dict[str, str], tuple[Move, ...], int]] = [
        ("a recorded move with its block", {"components/aws/x/main.tf": block}, (move,), 0),
        ("the block deleted", {"components/aws/x/main.tf": ""}, (move,), 1),
        (
            "the block commented out with #",
            {"components/aws/x/main.tf": "".join("# " + line + "\n" for line in block.splitlines())},
            (move,),
            1,
        ),
        (
            "the block inside a /* */ comment",
            {"components/aws/x/main.tf": "/*\n" + block + "*/\n"},
            (move,),
            1,
        ),
        (
            "the block rewritten to another target",
            {"components/aws/x/main.tf": block.replace('a.new["k"]', "a.other")},
            (move,),
            2,
        ),
        (
            "the block in another directory",
            {"components/aws/y/main.tf": block},
            (move,),
            2,
        ),
        ("a block nothing records", {"components/aws/x/main.tf": block}, (), 1),
        (
            "to written before from, and spaced apart",
            {"components/aws/x/moves.tf": '  moved   {\n    to = a.new["k"]\n\n    from = a.old\n  }\n'},
            (move,),
            0,
        ),
        ("a block with no from", {"components/aws/x/main.tf": "moved {\n  to = a.new\n}\n"}, (), 1),
        (
            "a comment after each address",
            {"components/aws/x/main.tf": block.replace("a.old", "a.old # was").replace('"k"]', '"k"] // now')},
            (move,),
            0,
        ),
        (
            "a key that holds a space and a #",
            {"components/aws/x/main.tf": block.replace('"k"', '"k #2"')},
            (Move("components/aws/x", "a.old", 'a.new["k #2"]'),),
            0,
        ),
    ]
    failed = 0
    for name, files, moves, want in cases:
        got = len(findings(files, moves))
        if got != want:
            failed += 1
            print(f"FAIL {name}: {got} finding(s), want {want}", file=sys.stderr)
    if failed:
        return 1
    print(f"moved-blocks self-test passed ({len(cases)} cases)")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if sys.argv[1:] == ["--self-test"] else main())
