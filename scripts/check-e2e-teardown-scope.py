#!/usr/bin/env python3
"""The e2e run destroys only what it created.

`scripts/e2e.sh` answers an exit with a teardown that deletes every Platform on the
cluster kubectl points at and destroys eight roots with `-auto-approve`. Two things
keep that aimed at the run's own cluster: the trap is set only after every refusal
has had its chance, and kubectl reads a kubeconfig of the run's own. Reading the
script for those lines would pass a trap set twice or a kubeconfig exported too
late, so this runs a copy of it with fake commands and reads what it called.

The copy sits in a scratch tree. Every command that could reach an account or a
cluster is a fake, first on a PATH that otherwise holds only the system's own
folders, and the check refuses to start unless each name resolves to its fake.

Nine runs:

  refused   a missing sibling repository, credentials for another account, a cluster
            that already exists, a cluster lookup that gives no answer, a model the
            account cannot use, and a model lookup that gives no answer. None may
            call terragrunt, or kubectl, at all.
  early     the first apply fails. The teardown destroys every root, and kubectl is
            not called, since no cluster was reached.
  late      the cluster is up and a later apply fails. The teardown deletes the
            Platforms, through the run's kubeconfig and never the caller's.
  out of time
            the minutes kept for the teardown are all that is left. Nothing is
            applied, and the teardown runs.

A failed run also deletes the ECR repository its images go to, and a refused one
calls neither ECR nor docker.

    scripts/check-e2e-teardown-scope.py
"""

from __future__ import annotations

import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
LEAVES = "live/aws/workload-development/us-east-1/development"
ACCOUNT = "000000000000"
ROOTS = {
    "network",
    "cluster",
    "cluster-addons",
    "secrets",
    "bedrock-guardrail",
    "cluster-bootstrap",
    "agent-iam",
    "tenant-substrate",
}
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"

LOG = 'printf \'%s\\n\' "$(basename "$0") kubeconfig=${KUBECONFIG:-} $*" >>"$FAKE_LOG"\n'
FAKES = {
    "aws": LOG
    + """case "$1 $2" in
  "sts get-caller-identity") echo "$FAKE_CALLER" ;;
  "eks describe-cluster")
    if [ -e "$FAKE_CLUSTER_UP" ]; then echo "development-platform"; exit 0; fi
    echo "An error occurred ($FAKE_LOOKUP_ERROR) when calling the DescribeCluster operation: fake" >&2
    exit 254 ;;
  "bedrock get-foundation-model-availability")
    [ "$FAKE_MODEL" = unanswered ] && { echo "An error occurred (ThrottlingException): fake" >&2; exit 254; }
    case " $* " in *" --model-id anthropic.fake-model "*) ;; *) echo "not a plain model id: $*" >&2; exit 254 ;; esac
    printf '%s\\tAUTHORIZED\\tAVAILABLE\\tAVAILABLE\\n' "$FAKE_MODEL" ;;
  "eks update-kubeconfig") echo "fake" >"$KUBECONFIG" ;;
esac
""",
    "terragrunt": LOG
    + """root=$(basename "$PWD")
echo "root=$root $1" >>"$FAKE_LOG"
if [ "$1" = apply ]; then
  [ "$root" = "$FAKE_FAILS_AT" ] && exit 1
  [ "$root" = cluster ] && : >"$FAKE_CLUSTER_UP"
fi
[ "$1 $root" = "destroy cluster" ] && rm -f "$FAKE_CLUSTER_UP"
exit 0
""",
    "kubectl": LOG,
    "tofu": LOG,
    "helm": LOG,
    "go": LOG,
    "curl": LOG + "echo 192.0.2.1\n",
    "docker": LOG,
    "npm": LOG,
    # The scaffold: the files e2e.sh looks for in the directory after -o.
    "npx": LOG
    + """while [ $# -gt 0 ]; do
  [ "$1" = -o ] && out=$2
  shift
done
mkdir -p "$out/infra/chart" "$out/chart"
for f in Dockerfile infra/platform.yaml platform.yaml infra/chart/values-development.yaml chart/values-development.yaml; do
  echo "      modelId: us.anthropic.fake-model" >"$out/$f"
done
""",
    # git is real but for a clone, which would reach the network.
    "git": """if [ "$1" = clone ]; then
  """
    + LOG
    + """  exit 0
fi
exec /usr/bin/git "$@"
""",
}


def write(path: pathlib.Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def run(work: pathlib.Path, **case: str | bool) -> tuple[int, list[str], str, str]:
    """One run of the copy: its exit code, what it called, its output, and the caller's kubeconfig."""
    tree = work / "landing-zone"
    for name in ("e2e.sh", "deadline.py"):
        write(tree / "scripts" / name, (ROOT / "scripts" / name).read_text())
    write(tree / "scripts" / "init-backend-aws.sh", "#!/bin/sh\nexit 0\n")
    write(tree / "scripts" / "reap-cluster-volumes.py", "")
    base = tree / LEAVES
    for root in ROOTS:
        (base / root).mkdir(parents=True)
    (base / "tenant-substrate/tenants.generated.json").write_text("{}\n")
    git = ["git", "-C", str(tree), "-c", "user.name=check", "-c", "user.email=check@localhost"]
    subprocess.run([*git, "init", "-q"], check=True)
    subprocess.run([*git, "add", "live", "scripts"], check=True)
    subprocess.run([*git, "commit", "-q", "-m", "tree"], check=True)

    fakes = work / "fakes"
    for name, body in FAKES.items():
        write(fakes / name, "#!/bin/bash\n" + body)
    path = f"{fakes}:{pathlib.Path(sys.executable).parent}:{SYSTEM_PATH}"
    for name in FAKES:
        if shutil.which(name, path=path) != str(fakes / name):
            sys.exit(f"FAIL  {name} does not resolve to its fake, so nothing was run")

    platform = work / "eks-agent-platform"
    if case.get("siblings", True):
        (platform / "charts/tenant").mkdir(parents=True)
    (work / "cloudgov").mkdir()
    cluster_up = work / "cluster-up"
    if case.get("standing"):
        cluster_up.touch()
    caller = work / "home/.kube/config"
    write(caller, "the caller's own cluster\n")
    log = work / "calls.log"
    log.touch()
    done = subprocess.run(
        ["/bin/bash", str(tree / "scripts/e2e.sh")],
        env={
            "PATH": path,
            "HOME": str(work / "home"),
            "TMPDIR": str(work),
            "KUBECONFIG": str(caller),
            "AWS_PROFILE": "",
            "E2E_ACCOUNT_ID": ACCOUNT,
            "E2E_EKS_AGENT_PLATFORM_DIR": str(platform),
            "E2E_CLOUDGOV_DIR": str(work / "cloudgov"),
            "FAKE_LOG": str(log),
            "FAKE_CALLER": str(case.get("caller", ACCOUNT)),
            "FAKE_CLUSTER_UP": str(cluster_up),
            "FAKE_LOOKUP_ERROR": str(case.get("lookup", "ResourceNotFoundException")),
            "FAKE_FAILS_AT": str(case.get("fails_at", "network")),
            "FAKE_MODEL": str(case.get("model", "AVAILABLE")),
            "E2E_RUN_MINUTES": str(case.get("minutes", "90")),
        },
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=90,
        check=False,
    )
    return done.returncode, log.read_text().splitlines(), done.stdout + done.stderr, str(caller)


def main() -> int:
    missing = sorted(root for root in ROOTS if not (ROOT / LEAVES / root).is_dir())
    if missing:
        print(f"FAIL  {LEAVES} holds no {', '.join(missing)}, so this is not the tree e2e.sh tears down")
        return 1

    failures: list[str] = []

    refused: dict[str, tuple[dict[str, str | bool], str]] = {
        "a missing sibling repository": ({"siblings": False}, "eks-agent-platform not found"),
        "credentials for another account": ({"caller": "111111111111"}, "creds are for"),
        "a cluster that already exists": ({"standing": True}, "already exists"),
        "a cluster lookup with no answer": ({"lookup": "ThrottlingException"}, "could not tell whether cluster"),
        "a model the account cannot use": ({"model": "NOT_AVAILABLE"}, "calls the model once"),
        "a model lookup with no answer": ({"model": "unanswered"}, "could not tell whether this account can use"),
    }
    for what, (case, says) in refused.items():
        with tempfile.TemporaryDirectory() as d:
            code, calls, output, _ = run(pathlib.Path(d), **case)
        if code == 0 or says not in output:
            failures.append(f"{what}: the run was not refused with '{says}' (exit {code})")
        for call in calls:
            if call.startswith(("terragrunt ", "kubectl ", "docker ")) or " ecr " in call:
                failures.append(f"{what}: a refused run still called: {call}")

    for fails_at in ("network", "cluster-bootstrap"):
        with tempfile.TemporaryDirectory() as d:
            code, calls, _, caller = run(pathlib.Path(d), fails_at=fails_at)
        what = f"an apply of {fails_at} that fails"
        if code == 0:
            failures.append(f"{what}: the run reported success")
        destroyed = {c.split()[0].removeprefix("root=") for c in calls if c.startswith("root=") and c.endswith(" destroy")}
        if destroyed != ROOTS:
            failures.append(f"{what}: the teardown did not destroy {sorted(ROOTS - destroyed)}")
        if not any(c.startswith("aws ") and " ecr delete-repository " in c for c in calls):
            failures.append(f"{what}: the teardown left the ECR repository")
        kubectl = [c for c in calls if c.startswith("kubectl ")]
        if fails_at == "network" and kubectl:
            failures.append(f"{what}: no cluster was reached, and kubectl was called: {kubectl[0]}")
        if fails_at == "cluster-bootstrap" and not any("delete platform --all" in c for c in kubectl):
            failures.append(f"{what}: the teardown left the Platforms, whose roles outlive the cluster")
        for call in kubectl:
            if f"kubeconfig={caller} " in call or "kubeconfig= " in call:
                failures.append(f"{what}: kubectl read the caller's kubeconfig: {call}")

    with tempfile.TemporaryDirectory() as d:
        code, calls, output, _ = run(pathlib.Path(d), minutes="32")
    what = "a run with no time left to apply"
    if code == 0 or "no time left to apply network" not in output:
        failures.append(f"{what}: the run did not stop for it (exit {code})")
    if any(c.startswith("root=") and c.endswith(" apply") for c in calls):
        failures.append(f"{what}: a root was applied all the same")
    if {c.split()[0].removeprefix("root=") for c in calls if c.endswith(" destroy")} != ROOTS:
        failures.append(f"{what}: the teardown did not destroy every root")

    if failures:
        print("e2e.sh reaches past the run's own cluster:\n")
        for failure in dict.fromkeys(failures):
            print(f"FAIL  {failure}")
        return 1
    print(f"✓ e2e.sh: {len(refused)} refusals destroy nothing, 2 failed runs tear down only their own "
          "cluster, and a run out of time applies nothing")
    return 0


if __name__ == "__main__":
    sys.exit(main())
