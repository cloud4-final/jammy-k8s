"""Read the Site A processor safety conditions before a descheduler pass."""

from datetime import datetime, timedelta, timezone
import json
import math
import os
from pathlib import Path
import re
import ssl
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

NODES = {"app-main", "app-a1", "app-a2"}
WORKLOAD = "jammy-platform-processor"
LABELS = {
    "app.kubernetes.io/name": "jammy-platform",
    "app.kubernetes.io/instance": "jammy-platform",
    "app.kubernetes.io/component": "processor",
}
K8S = "https://kubernetes.default.svc"
VM = "http://vm.monitoring.svc:8428/api/v1/query"
TOKEN_PATH = Path("/var/run/secrets/kubernetes.io/serviceaccount")


class Blocked(Exception):
    """The required evidence is missing or the observed state is unsafe."""


def require(condition, reason):
    if not condition:
        raise Blocked(reason)


def condition(resource, name):
    return next(
        (item for item in resource["status"].get("conditions", []) if item["type"] == name),
        {},
    )


def check_nodes(items, now):
    nodes = {node["metadata"]["labels"]["kubernetes.io/hostname"]: node for node in items}
    require(len(items) == len(NODES) and nodes.keys() == NODES, "unexpected_site_a_nodes")
    for name, node in nodes.items():
        node_spec = node["spec"]
        require(
            not node_spec.get("unschedulable")
            and not any(taint["effect"] in {"NoSchedule", "NoExecute"} for taint in node_spec.get("taints", [])),
            f"{name}:not_schedulable",
        )
        ready = condition(node, "Ready")
        require(ready.get("status") == "True", f"{name}:not_ready")
        ready_since = datetime.fromisoformat(ready["lastTransitionTime"].replace("Z", "+00:00"))
        require(now - ready_since >= timedelta(minutes=5), f"{name}:ready_less_than_5m")


def check_processor(deployment, pods, budget):
    status = deployment["status"]
    require(
        deployment["spec"]["replicas"] == 4
        and deployment["metadata"]["generation"] == status["observedGeneration"]
        and all(status.get(key) == 4 for key in ("replicas", "updatedReplicas", "readyReplicas", "availableReplicas"))
        and not status.get("terminatingReplicas", 0)
        and not deployment["spec"].get("paused", False),
        "processor_rollout_or_not_4_ready",
    )
    require(len(pods) == 4, "unexpected_processor_pod_count")
    require(
        all(
            not pod["metadata"].get("deletionTimestamp") and condition(pod, "Ready").get("status") == "True"
            for pod in pods
        ),
        "processor_pod_not_ready_or_terminating",
    )
    budget_spec = budget["spec"]
    budget_status = budget["status"]
    require(
        budget_spec.get("selector") == {"matchLabels": LABELS}
        and budget_spec.get("maxUnavailable") == 1
        and budget_spec.get("unhealthyPodEvictionPolicy", "IfHealthyBudget") == "IfHealthyBudget"
        and budget["metadata"]["generation"] == budget_status["observedGeneration"]
        and budget_status["currentHealthy"] == 4
        and budget_status["desiredHealthy"] == 3
        and budget_status["expectedPods"] == 4
        and budget_status["disruptionsAllowed"] == 1
        and not budget_status.get("disruptedPods"),
        "pdb_does_not_allow_one_disruption",
    )


def blocks_autoscaling(items, field, default_kind):
    return any(
        target["name"] == WORKLOAD and target.get("kind", default_kind) == "Deployment"
        for item in items
        for target in [item["spec"][field]]
    )


def check_flux(release):
    status = release["status"]
    ready = condition(release, "Ready")
    generation = release["metadata"]["generation"]
    latest = next(iter(status.get("history", ())), {})
    require(
        not release["spec"].get("suspend")
        and status["observedGeneration"] == generation
        and ready.get("observedGeneration") == generation
        and ready.get("status") == "True"
        and condition(release, "Reconciling").get("status") != "True"
        and latest.get("status") == "deployed"
        and bool(status.get("lastAttemptedConfigDigest"))
        and latest.get("configDigest") == status["lastAttemptedConfigDigest"],
        "processor_helmrelease_not_settled",
    )


def get_json(url, token=None, ca=None):
    request = Request(url, headers={"Authorization": f"Bearer {token}"} if token else {})
    with urlopen(request, context=ca, timeout=4) as response:
        return json.load(response)


def metric(query, key, expected):
    data = get_json(f"{VM}?{urlencode({'query': query})}")
    require(data.get("status") == "success", "metrics_query_failed")
    rows = data["data"]["result"]
    values = {row["metric"][key]: float(row["value"][1]) for row in rows}
    require(
        len(rows) == len(expected)
        and values.keys() == expected
        and all(math.isfinite(value) and value >= 0 for value in values.values()),
        f"missing_or_invalid_{key}_metrics",
    )
    return values


def fresh(selector):
    return f"({selector} and timestamp({selector}) >= time() - 60)"


def check_metrics():
    queue_baseline = os.environ.get("PROCESSOR_MAX_QUEUE_PER_STREAM", "")
    ack_baseline = os.environ.get("PROCESSOR_MAX_ACK_PENDING_PER_STREAM", "")
    require(queue_baseline and ack_baseline, "queue_baseline_is_required")
    queue_max, ack_max = int(queue_baseline), int(ack_baseline)
    require(queue_max >= 0 and ack_max >= 0, "invalid_queue_baseline")
    streams = {"raw-a1", "raw-a2"}
    filters = '{site="jammy-a",consumer_name="processor",stream_name=~"raw-a1|raw-a2"}'
    for suffix, limit in (("pending", queue_max), ("ack_pending", ack_max)):
        samples = metric(
            f"max by (stream_name) ({fresh('jetstream_consumer_num_' + suffix + filters)})",
            "stream_name", streams,
        )
        require(max(samples.values()) <= limit, f"processor_{suffix}_above_baseline")

    counter = "http_server_request_duration_seconds_count"
    labels = 'job="jammy",site="jammy-a",namespace="jammy",component=~"ingest-a1|ingest-a2",http_route="/v1/batches",http_request_method="POST"'
    traffic = f"{counter}{{{labels}}}"
    errors = f'{counter}{{{labels},http_response_status_code!~"2.."}}'
    expected = {"ingest-a1", "ingest-a2"}
    metric(f"sum by (component) ({fresh(traffic)})", "component", expected)
    increases = metric(
        f"(sum by (component) (increase({errors}[10m]))) or on(component) "
        f"(0 * sum by (component) (increase({traffic}[10m])))",
        "component", expected,
    )
    require(max(increases.values()) == 0, "recent_ingest_errors")


def main():
    ca = ssl.create_default_context(cafile=str(TOKEN_PATH / "ca.crt"))
    token = (TOKEN_PATH / "token").read_text().strip()

    def kubernetes(path):
        return get_json(f"{K8S}{path}", token, ca)

    now = datetime.now(timezone.utc)
    check_nodes(kubernetes("/api/v1/nodes?labelSelector=jammy.io%2Frole%3Dapp")["items"], now)
    deployment = kubernetes(f"/apis/apps/v1/namespaces/jammy/deployments/{WORKLOAD}")
    selector = ",".join(f"{label}={value}" for label, value in LABELS.items())
    pods = kubernetes(f"/api/v1/namespaces/jammy/pods?{urlencode({'labelSelector': selector})}")["items"]
    budget = kubernetes(f"/apis/policy/v1/namespaces/jammy/poddisruptionbudgets/{WORKLOAD}")
    check_processor(deployment, pods, budget)

    hpas = kubernetes("/apis/autoscaling/v2/namespaces/jammy/horizontalpodautoscalers")["items"]
    require(not blocks_autoscaling(hpas, "scaleTargetRef", ""), "processor_hpa_exists")
    try:
        scaled_objects = kubernetes("/apis/keda.sh/v1alpha1/namespaces/jammy/scaledobjects")["items"]
    except HTTPError as error:
        if error.code != 404:
            raise
        scaled_objects = []
    require(not blocks_autoscaling(scaled_objects, "scaleTargetRef", "Deployment"), "processor_keda_exists")

    flux_ns = os.environ.get("PROCESSOR_HELMRELEASE_NAMESPACE", "")
    flux_release = os.environ.get("PROCESSOR_HELMRELEASE", "")
    require(bool(flux_ns) == bool(flux_release), "helmrelease_reference_incomplete")
    if flux_release:
        require(
            all(re.fullmatch(r"[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?", name) for name in (flux_ns, flux_release)),
            "invalid_helmrelease_reference",
        )
        check_flux(kubernetes(f"/apis/helm.toolkit.fluxcd.io/v2/namespaces/{flux_ns}/helmreleases/{flux_release}"))
    check_metrics()
    print("gate: pass")


if __name__ == "__main__":
    try:
        main()
    except Blocked as error:
        raise SystemExit(f"gate: blocked: {error}") from None
    except (OSError, URLError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"gate: unavailable: {type(error).__name__}") from None
