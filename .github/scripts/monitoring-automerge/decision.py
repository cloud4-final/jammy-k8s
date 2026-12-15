"""Read-only eligibility check for the monitoring deploy lane."""

import argparse
import base64
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import time

import yaml


CHART = "deploy/monitoring"
SITES = ("site-a", "site-b")
KINDS = {"ClusterRole", "ClusterRoleBinding", "Role", "RoleBinding", "NetworkPolicy"}
CHECKS = ("Lint, unittest, and validate Helm charts", "ShellCheck scripts", "ladder-checks / run")
POLL_INTERVAL = 20
POLL_LIMIT = 600
INPUT_ERRORS = (
    OSError, ValueError, KeyError, TypeError, yaml.YAMLError,
    tarfile.TarError, subprocess.SubprocessError,
)


def read_input(read):
    try:
        return read()
    except INPUT_ERRORS:
        return None


def api(endpoint, paginate=False, timeout=60):
    command = ["gh", "api", "--method", "GET"]
    if paginate:
        command.extend(("--paginate", "--slurp"))
    env = dict(os.environ)
    if env.get("GITHUB_TOKEN"):
        env["GH_TOKEN"] = env["GITHUB_TOKEN"]
    return json.loads(subprocess.check_output(
        [*command, endpoint], env=env, stderr=subprocess.DEVNULL, timeout=timeout,
    ))


def lane_state():
    catalog = api("repos/cloud4-final/jammy-docs/contents/ci/catalog.yaml?ref=main")
    lanes = yaml.safe_load(base64.b64decode(catalog["content"]))["lanes"]
    states = [lane["state"] for lane in lanes if lane["id"] == "DEPLOY-monitoring"]
    return states[0] if len(states) == 1 else None


def check_result(runs, name, sha):
    if runs is None:
        return "fail: check runs unavailable"
    matches = [
        run for run in runs
        if run["name"] == name and run["head_sha"] == sha
        and run["app"]["slug"] == "github-actions"
    ]
    if not matches:
        return "pending: check run missing"
    if any(run["status"] == "completed" and run["conclusion"] != "success" for run in matches):
        return "fail: check did not succeed"
    if any(run["status"] != "completed" for run in matches):
        return "pending: check in progress"
    return "pass"


def mergeability_result(pr):
    if pr is None:
        return "fail: PR unavailable"
    state = pr.get("mergeable_state")
    if state in ("dirty", "blocked"):
        return f"fail: mergeable_state={state}"
    if pr.get("mergeable") is False:
        return "fail: PR is not mergeable"
    if pr.get("mergeable") is not True or state in (None, "unknown"):
        return "pending: mergeability unknown"
    return "pass"


def poll_checks_and_mergeability(repo, endpoint, pr):
    sha = pr["head"]["sha"]
    deadline = time.monotonic() + POLL_LIMIT
    runs_url = f"repos/{repo}/commits/{sha}/check-runs?per_page=100"
    while True:
        runs = read_input(lambda: [
            run for page in api(runs_url, paginate=True, timeout=min(60, max(0.001, deadline - time.monotonic())))
            for run in page["check_runs"]
        ])
        if pr["state"] != "open":
            return runs, pr
        latest = read_input(lambda: api(endpoint, timeout=min(60, max(0.001, deadline - time.monotonic()))))
        if latest is None or any(latest[ref]["sha"] != pr[ref]["sha"] for ref in ("base", "head")):
            return runs, None
        checks_pending = any(check_result(runs, name, sha).startswith("pending:") for name in CHECKS)
        mergeability_pending = mergeability_result(latest).startswith("pending:")
        remaining = deadline - time.monotonic()
        if latest["state"] != "open" or not (checks_pending or mergeability_pending) or remaining <= 0:
            return runs, latest
        time.sleep(min(POLL_INTERVAL, remaining))
        if remaining <= POLL_INTERVAL:
            return runs, latest


def manifests(documents):
    for doc in documents:
        if doc is None:
            continue
        if not isinstance(doc, dict) or not isinstance(doc.get("kind"), str):
            raise ValueError("invalid rendered document")
        if doc["kind"] == "List":
            yield from manifests(doc["items"])
        elif doc["kind"] in KINDS:
            yield json.dumps(doc, sort_keys=True)


def protected_render(directory, site):
    if directory is None:
        return None
    contents = (directory / f"values-{site}.yaml").read_text()
    return sorted(manifests(yaml.safe_load_all(contents)))


def render_result(base, head, site):
    before = read_input(lambda: protected_render(base, site))
    after = read_input(lambda: protected_render(head, site))
    if before is None or after is None:
        return "fail: template failed or render unavailable"
    return "pass" if before == after else "fail: RBAC or NetworkPolicy changed"


def paths_result(files, pr):
    if files is None or (pr and len(files) != pr["changed_files"]):
        return "fail: changed file list incomplete"
    paths = [entry[key] for entry in files for key in ("filename", "previous_filename") if key in entry]
    if not paths or any(not path.startswith(f"{CHART}/") for path in paths):
        return "fail: changes outside deploy/monitoring or empty list"
    return "pass"


def evaluate(lane, pr, files, runs, base, head):
    sha = pr["head"]["sha"] if pr else None
    gates = {
        "Lane": {"auto": "pass", "manual": "fail: lane=manual"}.get(lane, "unknown: lane unavailable"),
        "PR": ("fail: PR unavailable" if pr is None else
               "fail: PR is closed" if pr["state"] != "open" else
               "fail: PR is draft" if pr["draft"] else "pass"),
        "Paths": paths_result(files, pr),
        "Mergeability": mergeability_result(pr),
    }
    gates.update((name, check_result(runs, name, sha)) for name in CHECKS)
    gates.update((f"Render {site}", render_result(base, head, site)) for site in SITES)
    reasons = [f"{gate}: {result}" for gate, result in gates.items() if result != "pass"]
    if lane == "manual":
        reasons[0] = "lane=manual" if len(reasons) > 1 else "lane=manual (eligible-if-auto)"
    decision = "manual: " + "; ".join(reasons) if reasons else "would-merge"
    return gates, decision


def render_chart(sha, destination):
    if os.environ.get("HELM_AVAILABLE") == "false":
        return
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("expected commit SHA")
    env = {key: value for key, value in os.environ.items() if key not in ("GH_TOKEN", "GITHUB_TOKEN")}
    quiet = {"env": env, "stderr": subprocess.DEVNULL, "timeout": 90}
    subprocess.run(["git", "fetch", "--no-tags", "origin", sha], check=True,
                   stdout=subprocess.DEVNULL, **quiet)
    archive = subprocess.check_output(["git", "archive", sha, CHART], **quiet)
    destination.mkdir()
    with tarfile.open(fileobj=io.BytesIO(archive)) as files:
        files.extractall(destination, filter="data")
    chart = destination / CHART
    for site in SITES:
        values = f"values-{site}.yaml"
        rendered = read_input(lambda: subprocess.check_output(
            ["helm", "template", "monitoring", str(chart), "--namespace", "monitoring",
             "-f", str(chart / values)],
            **quiet,
        ))
        if rendered is not None:
            (destination / values).write_bytes(rendered)


def live_inputs(number, directory):
    repo = os.environ.get("GITHUB_REPOSITORY", "cloud4-final/jammy-k8s")
    endpoint = f"repos/{repo}/pulls/{number}"
    lane = read_input(lane_state)
    pr = read_input(lambda: api(endpoint))
    files = read_input(lambda: [
        entry for page in api(f"{endpoint}/files?per_page=100", paginate=True) for entry in page
    ])
    base, head = directory / "base", directory / "head"
    runs = None
    if pr is not None:
        runs, latest = poll_checks_and_mergeability(repo, endpoint, pr)
        for ref, destination in (("base", base), ("head", head)):
            read_input(lambda: render_chart(pr[ref]["sha"], destination))
        pr = latest
    return lane, pr, files, runs, base, head


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--pr", type=int)
    mode.add_argument("--lane")
    for name in ("pr-json", "files-json", "checks-json", "base-render", "head-render"):
        parser.add_argument(f"--{name}", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        if args.pr is not None:
            inputs = live_inputs(args.pr, Path(directory))
        else:
            if any(path is None for path in (
                args.pr_json, args.files_json, args.checks_json, args.base_render, args.head_render,
            )):
                parser.error("--lane requires --pr-json, --files-json, --checks-json, --base-render and --head-render")
            runs = read_input(lambda: json.loads(args.checks_json.read_text())["check_runs"])
            inputs = (
                args.lane,
                read_input(lambda: json.loads(args.pr_json.read_text())),
                read_input(lambda: json.loads(args.files_json.read_text())),
                runs, args.base_render, args.head_render,
            )
        gates, decision = evaluate(*inputs)
    summary = "| Gate | Result |\n| --- | --- |\n"
    summary += "".join(f"| {gate} | {result} |\n" for gate, result in gates.items())
    summary += f"\n{decision}\n"
    print(summary, end="")
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with Path(path).open("a") as output:
            output.write(summary)


if __name__ == "__main__":
    main()
