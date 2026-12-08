#!/usr/bin/env python3
"""The two fleet permissions-boundary ceilings grant the same actions.

WHY THIS EXISTS

`fleet-hub` and `fleet-vend` each author a permissions boundary that caps the
same roles: the cluster roles the fleet mints, and the agent-platform operator
role that runs on every cluster those roles build. A boundary is a ceiling, so
an action granted on a role's identity policy but missing from the ceiling is
silently clipped — the grant is accepted, appears in the console, and denies at
call time.

That produces a failure with no error at the point of the mistake. An operator
capability added to one ceiling and not the other works on a directly-applied
cluster and 403s on every vended one, which reads as a broken cluster rather
than a missing grant. The `aps:` reads and the `xray:` writes both landed this
way: each needed adding in two files, and each carried a comment saying so.

A comment saying "fix this in the same two places" is a memorial, not a control.
It records that the class exists and does nothing when the next action lands in
one file only. This gate is that sentence made enforceable.

WHAT IT CHECKS

The action sets of the two top-level ceiling statements are equal. So are the
statements each boundary scopes to one kind of resource, cluster-bootstrap's AI
gateway seeds and the agent-platform operator's schedule groups, and each such
pair must also name the same resource. A divergence in actions may be waived on
the granting line with

    "s3:*",  # ceiling-divergence-ok: <reason>

A waiver is per-action and needs a reason, so a deliberate asymmetry is stated
once and an accidental one has to be argued for rather than merely committed.

VIEW

Comments are blanked before actions are read: a commented-out action is not
granted, and an action named in prose is not a grant. The waiver is read from
the RAW line, because the waiver IS a comment — the two views answer different
questions and neither can serve both.

Exit 0 = the ceilings agree, or every divergence is waived with a reason.
Exit 1 = an unwaived divergence, a ceiling that could not be found, or a
ceiling so small the extraction plainly did not work.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from _hcl import blank_comments

ROOT = Path(__file__).resolve().parent.parent

# Each pair of statements the two boundaries must agree on: (file, Sid) of each,
# and the floor under which an extraction failure is likelier than a real
# statement. Named rather than discovered: a discovery rule broad enough to find
# them would also find the deny statements and the bucket policies that
# legitimately differ. The first pair is each boundary's ceiling over "*", about
# 30 actions each. The second is the statement each scopes to cluster-bootstrap's
# AI gateway seeds, nine actions on one resource. The third is the statement each
# scopes to the agent-platform operator's schedule groups, four actions.
PAIRS: list[tuple[tuple[str, str], tuple[str, str], int]] = [
    (("components/aws/fleet-hub/main.tf", "HubCeiling"),
     ("components/aws/fleet-vend/main.tf", "InfraProvisioningCeiling"), 20),
    (("components/aws/fleet-hub/main.tf", "AIGatewaySeedsCeiling"),
     ("components/aws/fleet-vend/main.tf", "AIGatewaySeedsCeiling"), 5),
    (("components/aws/fleet-hub/main.tf", "OperatorScheduleGroupsCeiling"),
     ("components/aws/fleet-vend/main.tf", "OperatorScheduleGroupsCeiling"), 2),
]

WAIVER = re.compile(r"#[ \t]*ceiling-divergence-ok:[ \t]*\S")
ACTION = re.compile(r'"([a-z0-9-]+:[A-Za-z0-9*]+)"')
RESOURCE = re.compile(r"Resource\s*=\s*(.+?)\s*$", re.M)


def ceiling_statement(rel: str, sid: str) -> tuple[dict[str, int], tuple[str, int] | None, str | None]:
    """One statement's actions -> {action: line number}, and its Resource as
    (text, line number).

    Returns ({}, None, reason) when the statement could not be read, so an
    extraction failure is never indistinguishable from a ceiling that grants
    nothing.
    """
    path = ROOT / rel
    if not path.exists():
        return {}, None, f"{rel} does not exist"
    code = blank_comments(path.read_text())

    m = re.search(rf'Sid\s*=\s*"{re.escape(sid)}"', code)
    if not m:
        return {}, None, f"{rel}: no statement with Sid {sid}"
    start = code.find("Action", m.end())
    open_bracket = code.find("[", start)
    close = code.find("]", open_bracket)
    if start < 0 or open_bracket < 0 or close < 0:
        return {}, None, f"{rel}: Sid {sid} has no bracketed Action list"

    found: dict[str, int] = {}
    for a in ACTION.finditer(code[open_bracket:close]):
        line = code.count("\n", 0, open_bracket + a.start()) + 1
        found.setdefault(a.group(1), line)
    r = RESOURCE.search(code, close)
    if not r:
        return {}, None, f"{rel}: Sid {sid} has no Resource after its Action list"
    return found, (r.group(1), code.count("\n", 0, r.start()) + 1), None


def waived(rel: str, line: int) -> bool:
    """Is the grant on this line waived? Read from the RAW text — a waiver is a comment."""
    raw = (ROOT / rel).read_text().splitlines()
    return 0 < line <= len(raw) and bool(WAIVER.search(raw[line - 1]))


def main() -> int:
    problems: list[str] = []
    shared = waivers = 0
    for (a_rel, a_sid), (b_rel, b_sid), floor in PAIRS:
        read: dict[str, tuple[dict[str, int], tuple[str, int] | None]] = {}
        for rel, sid in ((a_rel, a_sid), (b_rel, b_sid)):
            acts, resource, why = ceiling_statement(rel, sid)
            if why:
                print(f"FAIL: {why}. Refusing to report a pass over a ceiling it could not read.", file=sys.stderr)
                return 1
            if len(acts) < floor:
                print(
                    f"FAIL: {rel} Sid {sid} yielded only {len(acts)} action(s), "
                    f"below the {floor} floor — the extraction, not the ceiling, "
                    f"is what changed. Refusing to report a pass.",
                    file=sys.stderr,
                )
                return 1
            read[rel] = (acts, resource)

        (a, a_res), (b, b_res) = read[a_rel], read[b_rel]
        for owner, owner_rel, other, other_rel, other_sid in (
                (a, a_rel, b, b_rel, b_sid), (b, b_rel, a, a_rel, a_sid)):
            for action, line in sorted(owner.items()):
                if action in other:
                    continue
                if waived(owner_rel, line):
                    waivers += 1
                    continue
                problems.append(
                    f"  {owner_rel}:{line}: {action} — granted here, absent from {other_rel} Sid {other_sid}"
                )
        if a_res and b_res and a_res[0] != b_res[0]:
            problems.append(
                f"  {b_rel}:{b_res[1]}: Sid {b_sid} names {b_res[0]}, and {a_rel}:{a_res[1]} "
                f"Sid {a_sid} names {a_res[0]}"
            )
        shared += len(set(a) & set(b))

    if problems:
        print("Fleet ceiling divergence:\n", file=sys.stderr)
        print("\n".join(problems), file=sys.stderr)
        print(
            "\nBoth boundaries cap the same cluster and agent-platform operator "
            "roles. An action in one ceiling and not the other, or a resource one "
            "names and the other does not, is granted on a directly-applied "
            "cluster and clipped on every vended one — an access denial at call "
            "time with nothing wrong at the point of the grant. Add it to both, or "
            "waive an action on the granting line with "
            "`# ceiling-divergence-ok: <reason>`.",
            file=sys.stderr,
        )
        return 1

    print(
        f"✓ the two fleet ceilings agree on {len(PAIRS)} statement pair(s) "
        f"({shared} shared action(s); {waivers} waived divergence(s))"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
