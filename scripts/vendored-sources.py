#!/usr/bin/env python3
"""Every vendored file is the bytes its record names, and its source has not moved on.

WHY

scripts/vendored.json records each file copied here byte for byte from another
repository: that repository, the path there, the commit the bytes were taken
at, and their SHA-256.

The copies are contracts. eks-gitops' contracts/falco-floor-page.json and
contracts/falco-floor-alarm.json record what the floor-tier Falco page and
ticket in components/aws/observability read where the floor gateway writes.
Each repository holds its own half to its own copy: eks-gitops its gateway,
this repository falco.tf (components/aws/observability/tests). A record that
names the wrong commit makes that test hold falco.tf to a contract nobody
wrote, and a contract changed there and not copied here leaves both halves
passing against different files, with the page reading what the gateway no
longer writes. Either looks exactly like a quiet cluster.

WHAT IT CHECKS

With no argument, as every pull request and push runs it: each copy here is
the file at its path in its repository at the recorded commit, read through
the GitHub API with ?ref=<commit>, and both hash to the SHA-256 the record
holds. A run of it depends only on that commit, never on what the source has
done since, so it cannot turn red under a change nobody made here.

With --behind, as a scheduled workflow runs it: each record's source on its
repository's default branch still hashes to the record's SHA-256. A source
that changed, or that is gone, is a finding. The remedy is to copy it here
byte for byte, move its record to that commit in the same change, and hold
this repository's half to what it now says. It is not a required check: a
contract edited in the source repository does not stop a merge here, it
fails the next scheduled run until it is copied.

EXIT STATUS

0 every record holds; 1 a finding, or no record to check; 2 a source could
not be read, so there is no verdict.

  vendored-sources.py              each copy is its source at the recorded commit
  vendored-sources.py --behind     no source has moved on past its recorded commit
  vendored-sources.py --self-test  hold both to planted cases, offline
"""

from __future__ import annotations

import email.message
import hashlib
import json
import os
import re
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
RECORD_REL = "scripts/vendored.json"
RECORD_KEYS = ("repo", "path", "commit", "sha256")
# A full commit SHA, never a branch or a tag: the pinned check reads the source at
# this ref, and a ref that moves would make it follow the source after all.
COMMIT = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")
GITHUB_API = "https://api.github.com"
HTTP_TIMEOUT = 60
ATTEMPTS = 3

Getter = Callable[[str], "bytes | None"]


class NoVerdict(Exception):
    """A source could not be read, so nothing can be said about it."""


def source_url(repo: str, path: str, ref: str | None = None) -> str:
    """The GitHub API URL of path in repo: at ref, or on the default branch."""
    url = f"{GITHUB_API}/repos/{repo}/contents/{urllib.parse.quote(path)}"
    return url if ref is None else f"{url}?ref={urllib.parse.quote(ref)}"


def fetch(url: str, token: str) -> bytes | None:
    """The raw bytes at url, or None when the API answers 404.

    A 5xx, a 429 or a connection that fails is tried again, up to ATTEMPTS
    times. Anything else the API refuses is refused again, so it is not.
    """
    headers = {"User-Agent": "landing-zone-vendored-sources", "Accept": "application/vnd.github.raw"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    problem: Exception | None = None
    for attempt in range(ATTEMPTS):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=headers),
                                        timeout=HTTP_TIMEOUT) as response:
                body: bytes = response.read()
                return body
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            problem = e
            if e.code < 500 and e.code != 429:
                break
        except (urllib.error.URLError, OSError) as e:
            problem = e
        if attempt + 1 < ATTEMPTS:
            time.sleep(2 ** attempt)
    raise NoVerdict(f"GET {url}: {problem}")


def records(root: Path) -> tuple[list[tuple[str, dict[str, str]]], list[str]]:
    """(complete records, findings) from scripts/vendored.json."""
    record_path = root / RECORD_REL
    if not record_path.is_file():
        return [], [f"{RECORD_REL} is not in the tree, so no vendored file is checked."]
    try:
        loaded = json.loads(record_path.read_text())
    except ValueError as e:
        return [], [f"{RECORD_REL} could not be read as JSON ({e}), so no vendored file is checked."]
    if not isinstance(loaded, dict) or not loaded:
        return [], [f"{RECORD_REL} records no vendored file, so a check over it would pass having "
                    "checked nothing."]
    out: list[tuple[str, dict[str, str]]] = []
    findings: list[str] = []
    for rel, entry in sorted(loaded.items()):
        if not (isinstance(entry, dict)
                and all(isinstance(entry.get(k), str) and entry[k] for k in RECORD_KEYS)):
            findings.append(f"{RECORD_REL}: the record for {rel} does not name its "
                            f"{', '.join(RECORD_KEYS)}, so it cannot be checked.")
        elif not COMMIT.fullmatch(entry["commit"]):
            findings.append(f"{RECORD_REL}: the record for {rel} names {entry['commit']!r} as its "
                            "commit, not a full 40-character commit SHA, so the pinned check would "
                            "follow wherever that ref moves.")
        elif not DIGEST.fullmatch(entry["sha256"]):
            findings.append(f"{RECORD_REL}: the record for {rel} holds {entry['sha256']!r} as its "
                            "SHA-256, not 64 lowercase hexadecimal digits, so no copy can match it.")
        else:
            out.append((rel, {k: entry[k] for k in RECORD_KEYS}))
    return out, findings


def check_pinned(root: Path, get: Getter) -> tuple[list[str], int]:
    """(findings, records checked): each copy is its source at the recorded commit.

    Raises NoVerdict when a source cannot be read.
    """
    held, findings = records(root)
    for rel, r in held:
        copy = root / rel
        if not copy.is_file():
            findings.append(f"{rel}: {RECORD_REL} records it, but it is not in the tree.")
            continue
        here = hashlib.sha256(copy.read_bytes()).hexdigest()
        if here != r["sha256"]:
            findings.append(f"{rel}: the copy here hashes to {here[:12]}, not the {r['sha256'][:12]} its "
                            f"record holds. It is vendored byte for byte: change it in {r['repo']}, "
                            "then copy it here and move the record in the same commit.")
            continue
        body = get(source_url(r["repo"], r["path"], r["commit"]))
        if body is None:
            findings.append(f"{rel}: {r['repo']} has no {r['path']} at {r['commit'][:12]}, the commit "
                            "its record names, so the record does not say where the copy came from.")
            continue
        there = hashlib.sha256(body).hexdigest()
        if there != r["sha256"]:
            findings.append(f"{rel}: {r['repo']}'s {r['path']} at {r['commit'][:12]} hashes to "
                            f"{there[:12]}, not the {r['sha256'][:12]} the copy here and its record "
                            "hold, so the record names a commit the copy was not taken at.")
    return findings, len(held)


def check_behind(root: Path, get: Getter) -> tuple[list[str], int]:
    """(findings, records checked): no source has moved on past its recorded commit.

    Raises NoVerdict when a source cannot be read.
    """
    held, findings = records(root)
    for rel, r in held:
        body = get(source_url(r["repo"], r["path"]))
        if body is None:
            findings.append(f"{rel}: {r['repo']} has no {r['path']} on its default branch, where "
                            f"{r['commit'][:12]} had it. Remove the copy, its record and what reads "
                            "it here, or record where the source went.")
            continue
        now = hashlib.sha256(body).hexdigest()
        if now != r["sha256"]:
            findings.append(f"{rel}: {r['repo']}'s {r['path']} has changed on its default branch "
                            f"since {r['commit'][:12]}: it hashes to {now[:12]}, and the copy here "
                            f"is {r['sha256'][:12]}. Copy it here byte for byte, move its record to "
                            f"that commit in {RECORD_REL} in the same change, and hold this "
                            "repository's half to what it now says.")
    return findings, len(held)


def main(root: Path = ROOT, get: Getter | None = None, behind: bool = False) -> int:
    token = os.environ.get("GITHUB_TOKEN", "")
    getter: Getter = get if get is not None else (lambda url: fetch(url, token))
    try:
        findings, checked = (check_behind if behind else check_pinned)(root, getter)
    except NoVerdict as e:
        print(f"vendored-sources: no verdict, a source could not be read: {e}", file=sys.stderr)
        return 2
    if findings:
        print(f"{len(findings)} finding(s) in the vendored files:\n", file=sys.stderr)
        for finding in findings:
            print(f"  {finding}", file=sys.stderr)
        return 1
    if behind:
        print(f"✓ no source of the {checked} vendored file(s) has moved on past its recorded commit")
    else:
        print(f"✓ every one of {checked} vendored file(s) is its source at the commit its record names")
    return 0


# --- self-test ----------------------------------------------------------------


class _Capture:
    """A stand-in for sys.stdout or sys.stderr that keeps what is written."""

    def __init__(self) -> None:
        self.text = ""

    def write(self, s: str) -> int:
        self.text += s
        return len(s)

    def flush(self) -> None:
        pass


def self_test() -> int:
    failures: list[str] = []
    cases = 0
    source = b'{"logGroup": "/aws/otel/<cluster>/logs"}\n'
    moved = source + b" "
    digest = hashlib.sha256(source).hexdigest()
    commit = "a" * 40
    record = {"repo": "o/r", "path": "contracts/c.json", "commit": commit, "sha256": digest}
    at_commit = source_url("o/r", "contracts/c.json", commit)
    on_default = source_url("o/r", "contracts/c.json")

    def tree(tmp: Path, recorded: object | None, raw: str | None = None,
             copy: bytes | None = source) -> Path:
        root = tmp / f"t{cases}"
        (root / "scripts").mkdir(parents=True)
        if raw is not None:
            (root / RECORD_REL).write_text(raw)
        elif recorded is not None:
            (root / RECORD_REL).write_text(json.dumps(recorded))
        if copy is not None:
            (root / "contracts").mkdir()
            (root / "contracts" / "c.json").write_bytes(copy)
        return root

    def serve(answers: dict[str, bytes | None]) -> Getter:
        def get(asked: str) -> bytes | None:
            if asked not in answers:
                raise AssertionError(f"asked for {asked}, which this case does not serve")
            return answers[asked]
        return get

    def unreadable(asked: str) -> bytes | None:
        raise NoVerdict(f"GET {asked}: 503")

    one = {"contracts/c.json": record}
    planted: list[tuple[str, bool, object | None, str | None, bytes | None, Getter, int, str]] = [
        # The pinned check, every pull request and push.
        ("pinned: the copy is the source at its commit", False, one, None, source,
         serve({at_commit: source}), 0, "at the commit its record names"),
        ("pinned: the source has moved on since, which it does not read", False, one, None, source,
         serve({at_commit: source, on_default: moved}), 0, "at the commit its record names"),
        ("pinned: the record names a commit the copy was not taken at", False, one, None, source,
         serve({at_commit: moved}), 1, "names a commit the copy was not taken at"),
        ("pinned: the recorded commit has no such file", False, one, None, source,
         serve({at_commit: None}), 1, "the commit its record names"),
        ("pinned: the copy here edited", False, one, None, moved,
         serve({}), 1, "the copy here hashes to"),
        ("pinned: the copy here gone", False, one, None, None,
         serve({}), 1, "it is not in the tree"),
        ("pinned: the source unreadable", False, one, None, source, unreadable, 2, "no verdict"),
        # The behind check, on a schedule.
        ("behind: the source unchanged", True, one, None, source,
         serve({on_default: source}), 0, "has moved on past its recorded commit"),
        ("behind: the source changed", True, one, None, source,
         serve({on_default: moved}), 1, "has changed on its default branch"),
        ("behind: the source gone", True, one, None, source,
         serve({on_default: None}), 1, "has no contracts/c.json on its default branch"),
        ("behind: the source unreadable", True, one, None, source, unreadable, 2, "no verdict"),
        # The record file, either way.
        ("no record file", False, None, None, source, serve({}), 1, "is not in the tree"),
        ("an empty record file", True, {}, None, source, serve({}), 1, "records no vendored file"),
        ("a record file that is not JSON", False, None, "{", source, serve({}), 1, "could not be read as JSON"),
        ("a record without its digest", True, {"contracts/c.json": {**record, "sha256": ""}}, None,
         source, serve({}), 1, "does not name its"),
        ("a record naming a branch as its commit", False, {"contracts/c.json": {**record, "commit": "main"}},
         None, source, serve({}), 1, "not a full 40-character commit SHA"),
        ("a record naming a short commit", False, {"contracts/c.json": {**record, "commit": commit[:12]}},
         None, source, serve({}), 1, "not a full 40-character commit SHA"),
        ("a record whose digest is not SHA-256 hex", True,
         {"contracts/c.json": {**record, "sha256": digest.upper()}}, None, source, serve({}), 1,
         "not 64 lowercase hexadecimal digits"),
    ]
    with tempfile.TemporaryDirectory(prefix="vendored-sources-self-test-") as tmp:
        for name, behind, recorded, raw, copy, get, want, said in planted:
            cases += 1
            root = tree(Path(tmp), recorded, raw, copy)
            with mock.patch.object(sys, "stderr", new_callable=_Capture) as err, \
                    mock.patch.object(sys, "stdout", new_callable=_Capture) as out:
                got = main(root, get, behind)
            text = err.text + out.text
            if got != want or said not in text:
                failures.append(f"{name}: exit {got} (wanted {want}), output {text!r} "
                                f"(wanted it to say {said!r})")

    class Response:
        def __init__(self, body: bytes):
            self.body = body

        def read(self) -> bytes:
            return self.body

        def __enter__(self) -> "Response":
            return self

        def __exit__(self, *exc: object) -> None:
            return None

    def http_error(code: int) -> urllib.error.HTTPError:
        return urllib.error.HTTPError(at_commit, code, "probe", email.message.Message(), None)

    sequences: list[tuple[str, list[object], bytes | None, bool, int]] = [
        ("a body at once", [Response(source)], source, False, 1),
        ("a 500 then a body", [http_error(500), Response(source)], source, False, 2),
        ("a refused connection then a body", [urllib.error.URLError("refused"), Response(source)],
         source, False, 2),
        ("a 404 is an answer", [http_error(404)], None, False, 1),
        ("a 403 is not retried", [http_error(403)], None, True, 1),
        ("a 429 is retried, then no verdict", [http_error(429)] * ATTEMPTS, None, True, ATTEMPTS),
    ]
    for name, outcomes, want_body, want_no_verdict, want_calls in sequences:
        cases += 1
        seen: list[urllib.request.Request] = []

        def opener(request: urllib.request.Request, timeout: float,
                   _outcomes: list[object] = list(outcomes),
                   _seen: list[urllib.request.Request] = seen) -> object:
            _seen.append(request)
            outcome = _outcomes.pop(0)
            if isinstance(outcome, Exception):
                raise outcome
            return outcome

        no_verdict = False
        got_body: bytes | None = None
        with mock.patch.object(urllib.request, "urlopen", opener), mock.patch.object(time, "sleep"):
            try:
                got_body = fetch(at_commit, "probe-token")
            except NoVerdict:
                no_verdict = True
        if (got_body != want_body or no_verdict != want_no_verdict or len(seen) != want_calls):
            failures.append(f"fetch, {name}: got {got_body!r}, no verdict {no_verdict}, after "
                            f"{len(seen)} call(s); wanted {want_body!r}, no verdict "
                            f"{want_no_verdict}, after {want_calls}")
        elif seen[0].get_header("Authorization") != "Bearer probe-token":
            failures.append(f"fetch, {name}: the request carried no token")
        elif seen[0].get_header("Accept") != "application/vnd.github.raw":
            failures.append(f"fetch, {name}: the request did not ask for the raw file")

    cases += 1
    asked: list[urllib.request.Request] = []

    def anonymous(request: urllib.request.Request, timeout: float) -> object:
        asked.append(request)
        return Response(source)

    with mock.patch.object(urllib.request, "urlopen", anonymous), \
            mock.patch.dict(os.environ, {"GITHUB_TOKEN": ""}), \
            tempfile.TemporaryDirectory(prefix="vendored-sources-self-test-") as tmp, \
            mock.patch.object(sys, "stdout", new_callable=_Capture):
        root = Path(tmp)
        (root / "scripts").mkdir()
        (root / "contracts").mkdir()
        (root / "contracts" / "c.json").write_bytes(source)
        (root / RECORD_REL).write_text(json.dumps(one))
        got = main(root)
    if (got != 0 or len(asked) != 1 or asked[0].has_header("Authorization")
            or asked[0].full_url != at_commit):
        failures.append(f"main with no token: exit {got} after {len(asked)} call(s), wanted 0 after "
                        f"one request for {at_commit} carrying no Authorization header")

    if failures:
        print(f"vendored-sources self-test FAILED: {len(failures)} of {cases} case(s)", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        return 1
    print(f"vendored-sources self-test passed ({cases} cases: a copy that is or is not its source at "
          "the recorded commit, edited or gone, whatever the source has done since; a source that "
          "has or has not moved on, or is gone; a source unreadable either way; a record file "
          "missing, empty, not JSON or incomplete; a record naming a branch or a short commit, or "
          "a digest that is not SHA-256 hex; and the fetch's retries, token, ref and raw-file "
          "request)")
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    if sys.argv[1:] in ([], ["--behind"]):
        sys.exit(main(behind=sys.argv[1:] == ["--behind"]))
    print("usage: vendored-sources.py [--behind | --self-test]", file=sys.stderr)
    sys.exit(2)
