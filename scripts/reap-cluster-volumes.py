#!/usr/bin/env python3
"""Delete the EBS volumes and snapshots a destroyed cluster leaves behind.

WHY THIS EXISTS

The cluster's EBS CSI driver creates a volume for each PersistentVolumeClaim its
workloads make (Loki, Tempo and Prometheus among them), and a snapshot for each
VolumeSnapshot. No OpenTofu state holds any of them, so destroying the cluster
leaves them behind, detached and billing. The driver tags each one
kubernetes.io/cluster/<cluster> = owned (components/aws/cluster configures it and
says why the value is `owned`), so once the cluster is gone that tag finds them.

destroy.yml runs this after a development destroy that took the cluster down,
and scripts/e2e.sh runs it in its teardown.

WHAT IT DELETES, IN THE CLUSTER'S REGION

  - Each volume tagged kubernetes.io/cluster/<cluster> = owned that is
    available: attached to nothing.
  - Each snapshot this account owns with that tag, except one a backup made:
    AWS Backup's (an aws:backup: tag) and Velero's (a velero.io/backup tag).
    Velero copies a volume's tags onto the snapshots it takes, and both belong
    to backups, which delete them with the backup or keep them for a restore.
    Development runs no Velero, but the script does not assume where it runs.

A resource tagged `shared` is left alone: that value says it outlives any one
cluster. Everything is listed before anything is deleted, so a listing that
fails deletes nothing.

WHAT IT REFUSES, DELETING NOTHING

  - The cluster still exists (exit 1). Its volumes are not orphans, and an
    available one can be a volume a pod is about to mount.
  - It cannot tell whether the cluster exists, a listing fails, or a listing
    holds something other than volume or snapshot ids (exit 2).
  - A cluster name or region that cannot be one (exit 2). The tag filter is
    built from the name, and a comma in it would change the filter.

A deletion that fails is reported by its AWS error code, never by its message,
which can carry an ARN and with it the account id. The other deletions still
run, and the exit is 1.

USAGE

  reap-cluster-volumes.py --cluster <name> --region <region>
  reap-cluster-volumes.py --self-test

Exit 0 = everything the tag found is deleted, or it found nothing.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Callable
from unittest import mock

CLUSTER_NAME = re.compile(r"[0-9A-Za-z][0-9A-Za-z_-]{0,99}", re.ASCII)
REGION = re.compile(r"[a-z]{2}(-[a-z]+)+-[0-9]+", re.ASCII)
VOLUME_ID = re.compile(r"vol-[0-9a-f]+", re.ASCII)
SNAPSHOT_ID = re.compile(r"snap-[0-9a-f]+", re.ASCII)
ERROR_CODE = re.compile(r"An error occurred \(([A-Za-z0-9.]+)\)", re.ASCII)
USAGE = "usage: reap-cluster-volumes.py --cluster <name> --region <region> | --self-test"
# The CLI bounds each request with its own connect and read timeouts; this bounds
# a whole call, a listing that pages through every volume in the region included.
CALL_TIMEOUT_SECONDS = 600

Aws = Callable[[list[str]], "subprocess.CompletedProcess[str]"]


def aws(args: list[str]) -> subprocess.CompletedProcess[str]:
    """One AWS CLI call, its output captured. A non-zero exit is returned, not raised."""
    return subprocess.run(["aws", *args], capture_output=True, text=True, check=False,
                          timeout=CALL_TIMEOUT_SECONDS)


def error_code(stderr: str) -> str:
    """The AWS error code in a CLI error, never its message."""
    found = ERROR_CODE.search(stderr)
    return found.group(1) if found else "no AWS error code"


def listed(call: Aws, args: list[str]) -> object:
    """A listing's JSON, or None when the call or its output fails."""
    done = call(args)
    if done.returncode != 0:
        return None
    try:
        return json.loads(done.stdout)
    except ValueError:
        return None


def volume_ids(found: object) -> list[str] | None:
    """The volume ids in a describe-volumes listing, or None for anything else."""
    if isinstance(found, list) and all(isinstance(v, str) and VOLUME_ID.fullmatch(v) for v in found):
        return [str(v) for v in found]
    return None


def made_by_a_backup(key: object) -> bool:
    return isinstance(key, str) and (key.startswith("aws:backup:") or key == "velero.io/backup")


def deletable_snapshots(found: object) -> list[str] | None:
    """The ids of the snapshots in a listing that no backup made, or None for a
    listing that is not one: each entry {"id": "snap-...", "keys": [tag keys]}."""
    if not isinstance(found, list):
        return None
    ids: list[str] = []
    for entry in found:
        if not (isinstance(entry, dict) and isinstance(entry.get("id"), str)
                and SNAPSHOT_ID.fullmatch(entry["id"]) and isinstance(entry.get("keys"), list)):
            return None
        if not any(made_by_a_backup(k) for k in entry["keys"]):
            ids.append(entry["id"])
    return ids


def reap(cluster: str, region: str, call: Aws) -> int:
    """List the cluster's orphaned volumes and snapshots, then delete each one."""
    owned = f"Name=tag:kubernetes.io/cluster/{cluster},Values=owned"
    found = call(["eks", "describe-cluster", "--region", region, "--name", cluster,
                  "--query", "cluster.status", "--output", "text"])
    if found.returncode == 0:
        print(f"::error title=The cluster still exists::{cluster} is {found.stdout.strip()}, so its "
              "volumes are not orphans. Nothing is deleted.", file=sys.stderr)
        return 1
    if "ResourceNotFoundException" not in found.stderr:
        print(f"::error title=Could not tell whether the cluster exists::eks describe-cluster for "
              f"{cluster} failed ({error_code(found.stderr)}). Nothing is deleted.", file=sys.stderr)
        return 2
    volumes = volume_ids(listed(call, [
        "ec2", "describe-volumes", "--region", region, "--filters", owned, "Name=status,Values=available",
        "--query", "Volumes[].VolumeId", "--output", "json"]))
    snapshots = deletable_snapshots(listed(call, [
        "ec2", "describe-snapshots", "--region", region, "--owner-ids", "self", "--filters", owned,
        "--query", "Snapshots[].{id: SnapshotId, keys: Tags[].Key}", "--output", "json"]))
    if volumes is None or snapshots is None:
        print(f"::error title=Could not list the cluster's volumes and snapshots::Listing what is tagged "
              f"as {cluster}'s failed or returned something else. Nothing is deleted.", file=sys.stderr)
        return 2
    if not volumes and not snapshots:
        print(f"No available EBS volume or snapshot is tagged as {cluster}'s.")
        return 0
    # The whole list first, so the log says what was going to go even when a
    # deletion part way through fails.
    print(f"Deleting {len(volumes)} EBS volume(s) and {len(snapshots)} snapshot(s) tagged as {cluster}'s: "
          + ", ".join(volumes + snapshots))
    failed = 0
    for kind, flag, ids in (("volume", "--volume-id", volumes), ("snapshot", "--snapshot-id", snapshots)):
        for resource in ids:
            done = call(["ec2", f"delete-{kind}", "--region", region, flag, resource])
            if done.returncode == 0:
                print(f"Deleted EBS {kind} {resource}.")
            else:
                failed += 1
                print(f"::error title=Could not delete an EBS {kind}::{resource} "
                      f"({error_code(done.stderr)}).", file=sys.stderr)
    return 1 if failed else 0


def main(argv: list[str], call: Aws = aws) -> int:
    if argv == ["--self-test"]:
        return self_test()
    opts = dict(zip(argv[::2], argv[1::2]))
    if len(argv) != 4 or sorted(opts) != ["--cluster", "--region"]:
        print(USAGE, file=sys.stderr)
        return 2
    cluster, region = opts["--cluster"], opts["--region"]
    if not (CLUSTER_NAME.fullmatch(cluster) and REGION.fullmatch(region)):
        print(f"::error title=Not a cluster name and region::{cluster!r} in {region!r}. "
              "Nothing is deleted.", file=sys.stderr)
        return 2
    try:
        return reap(cluster, region, call)
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"::error title=Could not run the AWS CLI::{type(e).__name__}. Nothing more is "
              "deleted.", file=sys.stderr)
        return 2


# --- self-test ------------------------------------------------------------------

ACCOUNT = "111122223333"
NOT_FOUND = "An error occurred (ResourceNotFoundException) when calling the DescribeCluster operation: No cluster found"


class FakeAws:
    """Answers each call the way the AWS CLI would for one account, and records it.

    `volumes` and `snapshots` are what each listing returns; `fail` names the
    calls (by their first argument after the service, or a resource id) that
    exit non-zero; `raises` is an exception the first call raises.
    """

    def __init__(self, *, exists: bool = False, volumes: object = (), snapshots: object = (),
                 fail: tuple[str, ...] = (), stdout: dict[str, str] | None = None,
                 raises: BaseException | None = None) -> None:
        self.exists, self.fail, self.raises = exists, fail, raises
        self.out = {"describe-volumes": json.dumps(list(volumes) if isinstance(volumes, tuple) else volumes),
                    "describe-snapshots": json.dumps(list(snapshots) if isinstance(snapshots, tuple) else snapshots)}
        self.out.update(stdout or {})
        self.calls: list[list[str]] = []

    def __call__(self, args: list[str]) -> subprocess.CompletedProcess[str]:
        self.calls.append(args)
        if self.raises is not None:
            raise self.raises
        op = args[1]
        failing = op in self.fail or any(a in self.fail for a in args)
        if op == "describe-cluster":
            if self.exists:
                return subprocess.CompletedProcess(args, 0, "ACTIVE\n", "")
            stderr = (f"An error occurred (AccessDeniedException): arn:aws:iam::{ACCOUNT}:role/x"
                      if failing else NOT_FOUND)
            return subprocess.CompletedProcess(args, 254, "", stderr)
        if failing:
            return subprocess.CompletedProcess(
                args, 254, "", f"An error occurred (UnauthorizedOperation): arn:aws:iam::{ACCOUNT}:role/x")
        return subprocess.CompletedProcess(args, 0, self.out.get(op, ""), "")

    def deleted(self) -> list[str]:
        return [c[-1] for c in self.calls if c[1].startswith("delete-")]


def checks() -> list[str]:
    """The behaviour destroy.yml and e2e.sh rely on: each failed case."""
    failures: list[str] = []

    def expect(name: str, got: object, want: object) -> None:
        if got != want:
            failures.append(f"{name}: got {got!r}, want {want!r}")

    def run(fake: FakeAws, argv: list[str] | None = None) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = main(argv or ["--cluster", "development-platform", "--region", "us-east-1"], fake)
        return code, out.getvalue(), err.getvalue()

    tag = "kubernetes.io/cluster/development-platform"
    own, backup = {"id": "snap-0a", "keys": [tag, "CSIVolumeSnapshotName"]}, \
        {"id": "snap-0b", "keys": [tag, "aws:backup:source-resource"]}
    velero = {"id": "snap-0c", "keys": [tag, "velero.io/backup", "velero.io/pv"]}
    fake = FakeAws(volumes=("vol-01", "vol-02"), snapshots=(own, backup, velero))
    code, out, _ = run(fake)
    expect("a gone cluster's available volumes and its own snapshots are deleted, AWS Backup's and Velero's kept",
           (code, fake.deleted()), (0, ["vol-01", "vol-02", "snap-0a"]))
    expect("each deletion is reported", out.count("Deleted EBS"), 3)
    expect("the whole list is printed before the first deletion",
           out.find("Deleting 2 EBS volume(s) and 1 snapshot(s) tagged as development-platform's: "
                    "vol-01, vol-02, snap-0a") < out.find("Deleted EBS") and "Deleting 2" in out, True)
    owned = "Name=tag:kubernetes.io/cluster/development-platform,Values=owned"
    listings = [c for c in fake.calls if c[1].startswith("describe-") and c[0] == "ec2"]
    expect("volumes are listed by the owned tag, available ones only",
           [owned in listings[0], "Name=status,Values=available" in listings[0]], [True, True])
    owners = listings[1][listings[1].index("--owner-ids") + 1] if "--owner-ids" in listings[1] else None
    expect("snapshots are listed by the owned tag, this account's only", [owned in listings[1], owners], [True, "self"])
    expect("every call names the region", all(c[c.index("--region") + 1] == "us-east-1" for c in fake.calls), True)
    expect("everything is listed before anything is deleted",
           [c[1] for c in fake.calls][:3], ["describe-cluster", "describe-volumes", "describe-snapshots"])

    fake = FakeAws(exists=True, volumes=("vol-01",))
    code, _, err = run(fake)
    expect("a cluster that still exists: exit 1, nothing listed or deleted",
           (code, len(fake.calls), "still exists" in err), (1, 1, True))

    fake = FakeAws(fail=("describe-cluster",), volumes=("vol-01",))
    code, _, err = run(fake)
    expect("a describe-cluster that fails otherwise: exit 2, nothing listed or deleted, the code alone",
           (code, len(fake.calls), "AccessDeniedException" in err, ACCOUNT in err), (2, 1, True, False))

    for op in ("describe-volumes", "describe-snapshots"):
        fake = FakeAws(fail=(op,), volumes=("vol-01",), snapshots=(own,))
        code, _, _ = run(fake)
        expect(f"a failing {op}: exit 2, nothing deleted", (code, fake.deleted()), (2, []))
    for label, stdout in (("volumes that are not JSON", {"describe-volumes": "not json"}),
                          ("an id that is not a volume's", {"describe-volumes": '["vol-01", "sg-0a"]'}),
                          ("volumes that are not a list", {"describe-volumes": '{"vol-01": 1}'}),
                          ("snapshots that are not a list", {"describe-snapshots": '"snap-0a"'}),
                          ("a snapshot that is not one", {"describe-snapshots": '[{"id": "vol-01", "keys": []}]'}),
                          ("a snapshot with no tag keys", {"describe-snapshots": '[{"id": "snap-0a", "keys": null}]'})):
        fake = FakeAws(volumes=("vol-01",), snapshots=(own,), stdout=stdout)
        code, _, _ = run(fake)
        expect(f"a listing holding {label}: exit 2, nothing deleted", (code, fake.deleted()), (2, []))

    fake = FakeAws(volumes=("vol-01", "vol-02"), snapshots=(own,), fail=("vol-01",))
    code, _, err = run(fake)
    expect("a deletion that fails: the rest still run, exit 1", (code, fake.deleted()),
           (1, ["vol-01", "vol-02", "snap-0a"]))
    expect("a failed deletion names the volume and its code, never the message",
           ("vol-01 (UnauthorizedOperation)" in err, ACCOUNT in err), (True, False))
    fake = FakeAws(snapshots=(own,), fail=("snap-0a",))
    code, _, err = run(fake)
    expect("a snapshot deletion that fails: exit 1", (code, "snap-0a (UnauthorizedOperation)" in err), (1, True))
    expect("an error with no code says so", error_code("Could not connect to the endpoint URL"), "no AWS error code")

    fake = FakeAws(snapshots=(backup, velero))
    code, out, _ = run(fake)
    expect("nothing but backups' snapshots: exit 0, nothing deleted, said",
           (code, fake.deleted(), "No available EBS volume or snapshot" in out), (0, [], True))

    for label, argv in (("a comma in the cluster name", ["--cluster", "a,Values=shared", "--region", "us-east-1"]),
                        ("a region that is not one", ["--cluster", "development-platform", "--region", "us-east-1;x"]),
                        ("no region", ["--cluster", "development-platform"]),
                        ("an unknown flag", ["--cluster", "x", "--zone", "us-east-1"]),
                        ("a flag given twice", ["--cluster", "x", "--cluster", "y"]),
                        ("an argument too many", ["--cluster", "x", "--region", "us-east-1", "--dry-run"])):
        fake = FakeAws(volumes=("vol-01",))
        code, _, _ = run(fake, argv)
        expect(f"{label}: exit 2, no call", (code, fake.calls), (2, []))
    for exc in (FileNotFoundError("aws"), subprocess.TimeoutExpired("aws", CALL_TIMEOUT_SECONDS)):
        fake = FakeAws(raises=exc)
        code, _, err = run(fake)
        expect(f"an AWS CLI that cannot run ({type(exc).__name__}): exit 2",
               (code, "Could not run the AWS CLI" in err), (2, True))

    # The path destroy.yml and e2e.sh take: main() with the real aws(), which runs
    # whatever `aws` is first on PATH. Here that is a stand-in answering as the CLI
    # would for a gone cluster with one volume, and recording each call.
    with tempfile.TemporaryDirectory(prefix="reap-cluster-volumes-self-test-") as tmp:
        log = os.path.join(tmp, "calls")
        stand_in = os.path.join(tmp, "aws")
        with open(stand_in, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\n"
                    f'echo "$*" >> "{log}"\n'
                    'case "$2" in\n'
                    f"  describe-cluster) echo '{NOT_FOUND}' >&2; exit 254 ;;\n"
                    "  describe-volumes) echo '[\"vol-0c\"]' ;;\n"
                    "  describe-snapshots) echo '[]' ;;\n"
                    "esac\n")
        os.chmod(stand_in, 0o755)
        printed = io.StringIO()
        with mock.patch.dict(os.environ, {"PATH": tmp}), contextlib.redirect_stdout(printed), \
                contextlib.redirect_stderr(io.StringIO()):
            code = main(["--region", "us-east-1", "--cluster", "development-platform"])
        with open(log, encoding="utf-8") as f:
            calls = [line.split()[:2] for line in f]
        expect("through the AWS CLI on PATH: the volume deleted, exit 0",
               (code, calls, "Deleted EBS volume vol-0c." in printed.getvalue()),
               (0, [["eks", "describe-cluster"], ["ec2", "describe-volumes"], ["ec2", "describe-snapshots"],
                    ["ec2", "delete-volume"]], True))
        complaint = io.StringIO()
        with mock.patch.dict(os.environ, {"PATH": os.path.join(tmp, "empty")}), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(complaint):
            code = main(["--cluster", "development-platform", "--region", "us-east-1"])
        expect("no AWS CLI on PATH: exit 2, said", (code, "FileNotFoundError" in complaint.getvalue()), (2, True))
    return failures


def meta_checks() -> list[str]:
    """The self-test's own failure path, made to happen once.

    A reaper that deletes the backups' snapshots too must be reported by the
    cases, and the self-test must then exit 1 and say so. The verdict is one
    expression rather than an if, so the line that reports it runs either way.
    """
    err = io.StringIO()
    keep_all = mock.patch.dict(globals(), {"deletable_snapshots": lambda found: [
        e["id"] for e in found] if isinstance(found, list) else None})
    with keep_all, contextlib.redirect_stderr(err):
        status = self_test(meta=False)
    return ["a reaper that deletes the backups' snapshots is not reported as a failure"] * (
        status != 1 or "self-test FAILED" not in err.getvalue())


def self_test(meta: bool = True) -> int:
    failures = checks() + (meta_checks() if meta else [])
    for line in failures:
        print(f"reap-cluster-volumes self-test FAILED: {line}", file=sys.stderr)
    if failures:
        return 1
    print("reap-cluster-volumes self-test passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
