from datetime import datetime, timedelta, timezone
import unittest
from unittest.mock import patch

import gate


class RecoveryGateTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 12, 18, 0, 0, tzinfo=timezone.utc)
        self.nodes = [
            {
                "metadata": {"labels": {"kubernetes.io/hostname": name}},
                "spec": {},
                "status": {"conditions": [{
                    "type": "Ready",
                    "status": "True",
                    "lastTransitionTime": (self.now - timedelta(minutes=5)).isoformat(),
                }]},
            }
            for name in sorted(gate.NODES)
        ]
        self.deployment = {
            "metadata": {"generation": 7},
            "spec": {"replicas": 4},
            "status": {
                "observedGeneration": 7, "replicas": 4, "updatedReplicas": 4,
                "readyReplicas": 4, "availableReplicas": 4,
            },
        }
        self.pods = [
            {"metadata": {}, "status": {"conditions": [{"type": "Ready", "status": "True"}]}}
            for _ in range(4)
        ]
        self.budget = {
            "metadata": {"generation": 1},
            "spec": {"maxUnavailable": 1, "selector": {"matchLabels": gate.LABELS.copy()}},
            "status": {
                "observedGeneration": 1, "currentHealthy": 4, "desiredHealthy": 3,
                "expectedPods": 4, "disruptionsAllowed": 1,
            },
        }

    def test_stable_nodes_and_four_ready(self):
        gate.check_nodes(self.nodes, self.now)
        gate.check_processor(self.deployment, self.pods, self.budget)

    def test_node_recovered_less_than_five_minutes_ago(self):
        with self.assertRaisesRegex(gate.Blocked, "ready_less_than_5m"):
            gate.check_nodes(self.nodes, self.now - timedelta(seconds=1))

    def test_unexpected_node_is_blocked(self):
        self.nodes[-1]["metadata"]["labels"]["kubernetes.io/hostname"] = "app-b1"
        with self.assertRaisesRegex(gate.Blocked, "unexpected_site_a_nodes"):
            gate.check_nodes(self.nodes, self.now)

    def test_cordon_blocks(self):
        self.nodes[0]["spec"]["unschedulable"] = True
        with self.assertRaisesRegex(gate.Blocked, "not_schedulable"):
            gate.check_nodes(self.nodes, self.now)

    def test_rollout_blocks(self):
        self.deployment["metadata"]["generation"] += 1
        with self.assertRaisesRegex(gate.Blocked, "processor_rollout"):
            gate.check_processor(self.deployment, self.pods, self.budget)

    def test_three_ready_block(self):
        self.deployment["status"]["readyReplicas"] = 3
        with self.assertRaisesRegex(gate.Blocked, "not_4_ready"):
            gate.check_processor(self.deployment, self.pods, self.budget)

    def test_terminating_pod_blocks_before_counters_change(self):
        self.pods[-1]["metadata"]["deletionTimestamp"] = self.now.isoformat()
        with self.assertRaisesRegex(gate.Blocked, "pod_not_ready_or_terminating"):
            gate.check_processor(self.deployment, self.pods, self.budget)

    def test_exhausted_budget_blocks(self):
        self.budget["status"]["disruptionsAllowed"] = 0
        with self.assertRaisesRegex(gate.Blocked, "pdb_does_not_allow"):
            gate.check_processor(self.deployment, self.pods, self.budget)

    def test_budget_for_a_different_selector_blocks(self):
        self.budget["spec"]["selector"]["matchLabels"]["app.kubernetes.io/component"] = "archiver"
        with self.assertRaisesRegex(gate.Blocked, "pdb_does_not_allow"):
            gate.check_processor(self.deployment, self.pods, self.budget)

    def test_missing_queue_baseline_blocks(self):
        with patch.dict(gate.os.environ, {}, clear=True):
            with self.assertRaisesRegex(gate.Blocked, "queue_baseline_is_required"):
                gate.check_metrics()

    def test_scaling_detection(self):
        self.assertTrue(gate.blocks_autoscaling(
            [{"spec": {"scaleTargetRef": {"name": gate.WORKLOAD}}}], "scaleTargetRef", "Deployment",
        ))
        self.assertFalse(gate.blocks_autoscaling(
            [{"spec": {"scaleTargetRef": {"name": "other", "kind": "Deployment"}}}], "scaleTargetRef", "",
        ))

    def test_missing_metric_series_cannot_be_treated_as_zero(self):
        response = {"status": "success", "data": {"result": [
            {"metric": {"stream_name": "raw-a1"}, "value": [0, "0"]},
        ]}}
        with patch.object(gate, "get_json", return_value=response):
            with self.assertRaisesRegex(gate.Blocked, "missing_or_invalid"):
                gate.metric("query", "stream_name", {"raw-a1", "raw-a2"})

    def test_queue_limit_blocks(self):
        thresholds = {"PROCESSOR_MAX_QUEUE_PER_STREAM": "0", "PROCESSOR_MAX_ACK_PENDING_PER_STREAM": "10"}
        with patch.dict(gate.os.environ, thresholds), patch.object(gate, "metric", return_value={"raw-a1": 1, "raw-a2": 0}):
            with self.assertRaisesRegex(gate.Blocked, "pending_above_baseline"):
                gate.check_metrics()

    def test_successful_flux_release_and_reconciling_block(self):
        ready = {"type": "Ready", "status": "True", "observedGeneration": 3}
        release = {
            "metadata": {"generation": 3},
            "spec": {},
            "status": {
                "observedGeneration": 3,
                "conditions": [ready],
                "lastAttemptedConfigDigest": "digest",
                "history": [{"status": "deployed", "configDigest": "digest"}],
            },
        }
        gate.check_flux(release)
        release["status"]["conditions"].append({"type": "Reconciling", "status": "True"})
        with self.assertRaisesRegex(gate.Blocked, "helmrelease_not_settled"):
            gate.check_flux(release)
