from collections import Counter
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

import yaml

CATALOG = "https://raw.githubusercontent.com/cloud4-final/jammy-docs/main/ci/catalog.yaml"
CHART = Path("deploy/monitoring")
PROTECTED = {"ClusterRole", "ClusterRoleBinding", "NetworkPolicy"}


def decision(lane, paths, protected_changed):
    reasons = []
    if lane != "auto":
        reasons.append(f"lane {lane}")
    if not paths or any(not path.startswith(f"{CHART}/") for path in paths):
        reasons.append("paths outside deploy/monitoring")
    if protected_changed:
        reasons.append("protected resources added or removed")
    return "manual: " + ", ".join(reasons) if reasons else "would-merge"


def protected_resources(manifests):
    resources = Counter()
    for doc in yaml.safe_load_all(manifests):
        if doc and doc.get("kind") in PROTECTED:
            metadata = doc["metadata"]
            namespace = ""
            if doc["kind"] == "NetworkPolicy":
                namespace = metadata.get("namespace", "monitoring")
            resources[doc["kind"], namespace, metadata["name"]] += 1
    return resources


def run(*args):
    return subprocess.check_output(
        args, stderr=subprocess.PIPE, timeout=90,
        env={key: value for key, value in os.environ.items() if key != "GH_TOKEN" or args[0] == "gh"},
    )


def render(sha, directory):
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("invalid commit SHA")
    run("git", "fetch", "--no-tags", "--depth=1", "origin", sha)
    # Use trusted checkout attributes so PR-controlled export-ignore cannot hide files.
    archive = run("git", "archive", "--worktree-attributes", sha, str(CHART))
    with tarfile.open(fileobj=io.BytesIO(archive)) as files:
        for member in files.getmembers():
            path = Path(member.name)
            if (path.is_absolute() or ".." in path.parts
                    or not (member.isfile() or member.isdir())):
                raise ValueError("unsafe chart archive")
        files.extractall(directory)

    chart = Path(directory) / CHART
    return tuple(
        protected_resources(run(
            "helm", "template", "monitoring", str(chart), "--namespace", "monitoring",
            "-f", str(chart / f"values-{site}.yaml"),
        ))
        for site in ("site-a", "site-b")
    )


def evaluate():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    run_prs = event.get("workflow_run", {}).get("pull_requests", [])
    if os.environ["GITHUB_EVENT_NAME"] == "workflow_run":
        if len(run_prs) != 1:
            return "manual: could not identify the triggering PR"
        number = run_prs[0]["number"]
    else:
        number = os.environ["PR_NUMBER"]
    if not re.fullmatch(r"[1-9][0-9]*", str(number)):
        return "manual: invalid PR number"

    endpoint = f"repos/{os.environ['GITHUB_REPOSITORY']}/pulls/{number}"
    pr = json.loads(run("gh", "api", endpoint))
    base, head = pr["base"]["sha"], pr["head"]["sha"]
    if run_prs and (base, head) != (run_prs[0]["base"]["sha"], run_prs[0]["head"]["sha"]):
        return "manual: PR refs differ from the completed run"

    pages = json.loads(run("gh", "api", "--paginate", "--slurp", f"{endpoint}/files?per_page=100"))
    files = [file for page in pages for file in page]
    if len(files) != pr["changed_files"]:
        return "manual: PR file list incomplete"
    paths = [file[key] for file in files for key in ("filename", "previous_filename") if key in file]

    catalog = yaml.safe_load(run("curl", "-fsSL", CATALOG))
    lane, = [item["state"] for item in catalog["lanes"] if item["id"] == "DEPLOY-monitoring"]
    if lane not in {"auto", "manual"}:
        return "manual: invalid lane state"

    with tempfile.TemporaryDirectory() as base_dir, tempfile.TemporaryDirectory() as head_dir:
        protected_changed = render(base, base_dir) != render(head, head_dir)
    latest = json.loads(run("gh", "api", endpoint))
    if (base, head) != (latest["base"]["sha"], latest["head"]["sha"]):
        return "manual: PR refs changed during evaluation"
    return decision(lane, paths, protected_changed)


if __name__ == "__main__":
    try:
        result = evaluate()
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            tarfile.TarError, yaml.YAMLError):
        result = "manual: could not verify lane, PR files or rendered manifests"
    print(result)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as output:
            print(result, file=output)
