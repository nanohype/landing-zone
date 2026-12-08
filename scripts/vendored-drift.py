#!/usr/bin/env python3
"""Every vendored file is still its source repository's current copy.

WHY

scripts/vendored.json records each file copied here byte for byte from another
repository: that repository, the path there, the commit the bytes were taken at,
and their SHA-256. check-workflow-id-masking.py holds each copy here to its
record, offline. Nothing there notices the source moving on.

The copies are contracts. eks-gitops' contracts/falco-floor-page.json and
contracts/falco-floor-alarm.json record what the floor-tier Falco page and
ticket in components/aws/observability read where the floor gateway writes.
Each repository holds its own half to its own copy: eks-gitops its gateway,
this repository falco.tf (components/aws/observability/tests). A contract
changed there and not copied here leaves both halves passing against
different files, and the page reading what the gateway no longer writes,
which looks exactly like a quiet cluster.

WHAT IT CHECKS

Each record's source, the file at its path on its repository's default
branch, read through the GitHub API, hashes to the SHA-256 the record holds.
A source that changed, or that is gone, is a finding. The remedy is to copy it
here byte for byte, move its record in the same commit, and hold this
repository's half to what it now says.

EXIT STATUS

0 every source is the copy here; 1 a finding, or no record to check; 2 a
source could not be read, so there is no verdict.

  vendored-drift.py              check every record against its source
  vendored-drift.py --self-test  hold the checks to planted cases, offline
"""

from __future__ import annotations

import email.message
import hashlib
import json
import os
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
GITHUB_API = "https://api.github.com"
HTTP_TIMEOUT = 60
ATTEMPTS = 3

Getter = Callable[[str], "bytes | None"]


class NoVerdict(Exception):
    """A source could not be read, so nothing can be said about it."""


def source_url(repo: str, path: str) -> str:
    """The GitHub API URL of path on repo's default branch."""
    return f"{GITHUB_API}/repos/{repo}/contents/{urllib.parse.quote(path)}"


def fetch(url: str, token: str) -> bytes | None:
    """The raw bytes at url, or None when the API answers 404.

    A 5xx, a 429 or a connection that fails is tried again, up to ATTEMPTS
    times. Anything else the API refuses is refused again, so it is not.
    """
    headers = {"User-Agent": "landing-zone-vendored-drift", "Accept": "application/vnd.github.raw"}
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


def check(root: Path, get: Getter) -> tuple[list[str], int]:
    """(findings, sources compared). Raises NoVerdict when a source cannot be read."""
    record_path = root / RECORD_REL
    if not record_path.is_file():
        return [f"{RECORD_REL} is not in the tree, so no vendored file is compared with its source."], 0
    try:
        records = json.loads(record_path.read_text())
    except ValueError as e:
        return [f"{RECORD_REL} could not be read as JSON ({e}), so no vendored file is compared "
                "with its source."], 0
    if not isinstance(records, dict) or not records:
        return [f"{RECORD_REL} records no vendored file, so this check would pass having compared "
                "nothing."], 0
    findings: list[str] = []
    compared = 0
    for rel, entry in sorted(records.items()):
        if not (isinstance(entry, dict)
                and all(isinstance(entry.get(k), str) and entry[k] for k in RECORD_KEYS)):
            findings.append(f"{RECORD_REL}: the record for {rel} does not name its "
                            f"{', '.join(RECORD_KEYS)}, so its source cannot be compared.")
            continue
        body = get(source_url(entry["repo"], entry["path"]))
        compared += 1
        if body is None:
            findings.append(f"{rel}: {entry['repo']} has no {entry['path']} on its default branch, "
                            f"where {entry['commit'][:12]} had it. Remove the copy, its record and "
                            "what reads it here, or record where the source went.")
            continue
        got = hashlib.sha256(body).hexdigest()
        if got != entry["sha256"]:
            findings.append(f"{rel}: {entry['repo']}'s {entry['path']} has changed since "
                            f"{entry['commit'][:12]}: it hashes to {got[:12]}, and the copy here is "
                            f"recorded as {entry['sha256'][:12]}. Copy it here byte for byte, move "
                            f"its record in {RECORD_REL} in the same commit, and hold this "
                            "repository's half to what it now says.")
    return findings, compared


def main(root: Path = ROOT, get: Getter | None = None) -> int:
    token = os.environ.get("GITHUB_TOKEN", "")
    getter: Getter = get if get is not None else (lambda url: fetch(url, token))
    try:
        findings, compared = check(root, getter)
    except NoVerdict as e:
        print(f"vendored-drift: no verdict, a source could not be read: {e}", file=sys.stderr)
        return 2
    if findings:
        print(f"{len(findings)} vendored file(s) are not their source's current copy:\n", file=sys.stderr)
        for finding in findings:
            print(f"  {finding}", file=sys.stderr)
        return 1
    print(f"✓ every one of {compared} vendored file(s) is its source repository's current copy")
    return 0


# --- self-test ----------------------------------------------------------------


def self_test() -> int:
    failures: list[str] = []
    cases = 0
    source = b'{"logGroup": "/aws/otel/<cluster>/logs"}\n'
    digest = hashlib.sha256(source).hexdigest()
    record = {"repo": "o/r", "path": "contracts/c.json", "commit": "a" * 40, "sha256": digest}
    url = source_url("o/r", "contracts/c.json")

    def tree(tmp: Path, records: object | None, raw: str | None = None) -> Path:
        root = tmp / f"t{cases}"
        (root / "scripts").mkdir(parents=True)
        if raw is not None:
            (root / RECORD_REL).write_text(raw)
        elif records is not None:
            (root / RECORD_REL).write_text(json.dumps(records))
        return root

    def serve(body: bytes | None) -> Getter:
        def get(asked: str) -> bytes | None:
            if asked != url:
                raise AssertionError(f"asked for {asked}, not {url}")
            return body
        return get

    def unreadable(asked: str) -> bytes | None:
        raise NoVerdict(f"GET {asked}: 503")

    planted: list[tuple[str, object | None, str | None, Getter, int, str]] = [
        ("the source unchanged", {"contracts/c.json": record}, None, serve(source), 0, ""),
        ("the source changed", {"contracts/c.json": record}, None, serve(source + b" "), 1, "has changed since"),
        ("the source gone", {"contracts/c.json": record}, None, serve(None), 1, "has no contracts/c.json"),
        ("the source unreadable", {"contracts/c.json": record}, None, unreadable, 2, "no verdict"),
        ("no record file", None, None, serve(source), 1, "is not in the tree"),
        ("an empty record file", {}, None, serve(source), 1, "records no vendored file"),
        ("a record file that is not JSON", None, "{", serve(source), 1, "could not be read as JSON"),
        ("a record without its digest", {"contracts/c.json": {**record, "sha256": ""}}, None,
         serve(source), 1, "does not name its"),
    ]
    with tempfile.TemporaryDirectory(prefix="vendored-drift-self-test-") as tmp:
        for name, records, raw, get, want, said in planted:
            cases += 1
            root = tree(Path(tmp), records, raw)
            with mock.patch.object(sys, "stderr", new_callable=_Capture) as err, \
                    mock.patch.object(sys, "stdout", new_callable=_Capture) as out:
                got = main(root, get)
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
        return urllib.error.HTTPError(url, code, "probe", email.message.Message(), None)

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
                got_body = fetch(url, "probe-token")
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
    unauthenticated: list[urllib.request.Request] = []

    def anonymous(request: urllib.request.Request, timeout: float) -> object:
        unauthenticated.append(request)
        return Response(source)

    with mock.patch.object(urllib.request, "urlopen", anonymous), \
            mock.patch.dict(os.environ, {"GITHUB_TOKEN": ""}), \
            tempfile.TemporaryDirectory(prefix="vendored-drift-self-test-") as tmp, \
            mock.patch.object(sys, "stdout", new_callable=_Capture):
        root = Path(tmp)
        (root / "scripts").mkdir()
        (root / RECORD_REL).write_text(json.dumps({"contracts/c.json": record}))
        got = main(root)
    if got != 0 or len(unauthenticated) != 1 or unauthenticated[0].has_header("Authorization"):
        failures.append(f"main with no token: exit {got} after {len(unauthenticated)} call(s), "
                        "wanted 0 after one request carrying no Authorization header")

    if failures:
        print(f"vendored-drift self-test FAILED: {len(failures)} of {cases} case(s)", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        return 1
    print(f"vendored-drift self-test passed ({cases} cases: a source unchanged, changed, gone or "
          "unreadable; a record file missing, empty, not JSON or incomplete; and the fetch's "
          "retries, token and raw-file request)")
    return 0


class _Capture:
    """A stand-in for sys.stdout or sys.stderr that keeps what is written."""

    def __init__(self) -> None:
        self.text = ""

    def write(self, s: str) -> int:
        self.text += s
        return len(s)

    def flush(self) -> None:
        pass


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    if sys.argv[1:]:
        print("usage: vendored-drift.py [--self-test]", file=sys.stderr)
        sys.exit(2)
    sys.exit(main())
