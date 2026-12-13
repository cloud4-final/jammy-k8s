import tempfile
import unittest
from pathlib import Path
import subprocess
from unittest.mock import patch

from decision import CHECKS, POLL_INTERVAL, POLL_LIMIT, SITES, evaluate, live_inputs, poll_checks_and_mergeability


class DecisionTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.base = Path(scratch.name) / "base"
        self.head = Path(scratch.name) / "head"
        sha = "a" * 40
        self.pr = {
            "state": "open", "draft": False, "changed_files": 1,
            "head": {"sha": sha}, "base": {"sha": "b" * 40},
            "mergeable": True, "mergeable_state": "clean",
        }
        self.files = [{"filename": "deploy/monitoring/Chart.yaml"}]
        self.runs = [
            {"name": name, "head_sha": sha, "app": {"slug": "github-actions"},
             "status": "completed", "conclusion": "success"}
            for name in CHECKS
        ]
        self.role = (
            "apiVersion: rbac.authorization.k8s.io/v1\n"
            "kind: ClusterRole\nmetadata: {name: monitoring}\n"
            "rules: [{apiGroups: [''], resources: [pods], verbs: [get]}]\n"
        )
        for directory in (self.base, self.head):
            directory.mkdir()
            for site in SITES:
                (directory / f"values-{site}.yaml").write_text(self.role)

    def evaluate(self, lane="auto"):
        return evaluate(lane, self.pr, self.files, self.runs, self.base, self.head)

    def test_manual_lane(self):
        gates, decision = self.evaluate("manual")
        self.assertEqual(decision, "manual: lane=manual (eligible-if-auto)")
        self.assertTrue(all(value == "pass" for key, value in gates.items() if key != "Lane"))

    def test_eligible(self):
        gates, decision = self.evaluate()
        self.assertEqual(decision, "would-merge")
        self.assertEqual(set(gates.values()), {"pass"})

    def test_other_path(self):
        for other_file in (
            {"filename": "docs/flux-monitoring.md"},
            {"filename": "deploy/monitoring/Chart.yaml", "previous_filename": "outside.yaml"},
        ):
            with self.subTest(file=other_file):
                self.files = [other_file]
                gates, decision = self.evaluate()
                self.assertTrue(gates["Paths"].startswith("fail:"))
                self.assertTrue(decision.startswith("manual: Paths:"))

    def test_draft(self):
        self.pr["draft"] = True
        gates, decision = self.evaluate()
        self.assertEqual(gates["PR"], "fail: PR is draft")
        self.assertTrue(decision.startswith("manual: PR:"))

    def test_pending_checks(self):
        self.runs[0].update(status="in_progress", conclusion=None)
        self.runs[1]["head_sha"] = "b" * 40
        gates, decision = self.evaluate()
        self.assertEqual(gates[CHECKS[0]], "pending: check in progress")
        self.assertEqual(gates[CHECKS[1]], "pending: check run missing")
        self.assertTrue(decision.startswith("manual:"))

    def test_in_place_cluster_role_change(self):
        (self.head / "values-site-b.yaml").write_text(self.role.replace("verbs: [get]", "verbs: [list]"))
        gates, decision = self.evaluate()
        self.assertEqual(gates["Render site-a"], "pass")
        self.assertEqual(gates["Render site-b"], "fail: RBAC or NetworkPolicy changed")
        self.assertTrue(decision.startswith("manual: Render site-b:"))

    def test_template_failure(self):
        (self.base / "values-site-a.yaml").unlink()
        gates, decision = self.evaluate("manual")
        self.assertEqual(gates["Render site-a"], "fail: template failed or render unavailable")
        self.assertEqual(gates["Render site-b"], "pass")
        self.assertIn("Render site-a", decision)
        self.assertNotIn("eligible-if-auto", decision)

    def test_pending_at_poll_bound(self):
        self.runs[0].update(status="in_progress", conclusion=None)
        self.pr.update(mergeable=None, mergeable_state="unknown")
        elapsed = 0

        def sleep(seconds):
            nonlocal elapsed
            elapsed += seconds

        def api(endpoint, **kwargs):
            return [{"check_runs": self.runs}] if endpoint.endswith("check-runs?per_page=100") else self.pr

        with (
            patch("decision.time.monotonic", side_effect=lambda: elapsed),
            patch("decision.time.sleep", side_effect=sleep) as wait,
            patch("decision.api", side_effect=api),
        ):
            self.runs, self.pr = poll_checks_and_mergeability("owner/repo", "pulls/1", self.pr)

        self.assertEqual(elapsed, POLL_LIMIT)
        self.assertEqual(wait.call_count, POLL_LIMIT // POLL_INTERVAL)
        self.assertTrue(all(call.args == (POLL_INTERVAL,) for call in wait.call_args_list))
        gates, decision = self.evaluate()
        self.assertEqual(gates[CHECKS[0]], "pending: check in progress")
        self.assertEqual(gates["Mergeability"], "pending: mergeability unknown")
        self.assertTrue(decision.startswith("manual:"))

    def test_ladder_failure(self):
        self.runs[2]["conclusion"] = "failure"
        gates, decision = self.evaluate()
        self.assertEqual(gates["ladder-checks / run"], "fail: check did not succeed")
        self.assertTrue(decision.startswith("manual: ladder-checks / run:"))

    def test_dirty_mergeability(self):
        self.pr["mergeable_state"] = "dirty"
        gates, decision = self.evaluate()
        self.assertEqual(gates["Mergeability"], "fail: mergeable_state=dirty")
        self.assertTrue(decision.startswith("manual: Mergeability:"))

    def test_catalog_fetch_error(self):
        responses = [subprocess.CalledProcessError(1, "gh api"), self.pr, [self.files]]
        with (
            patch("decision.api", side_effect=responses),
            patch("decision.poll_checks_and_mergeability", return_value=(self.runs, self.pr)),
            patch("decision.render_chart"),
        ):
            gates, decision = evaluate(*live_inputs(1, self.base.parent))
        self.assertEqual(gates["Lane"], "unknown: lane unavailable")
        self.assertTrue(decision.startswith("manual: Lane: unknown:"))
