import tempfile
import unittest
from pathlib import Path

from decision import CHECKS, SITES, evaluate


class DecisionTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.base = Path(scratch.name) / "base"
        self.head = Path(scratch.name) / "head"
        sha = "a" * 40
        self.pr = {"state": "open", "draft": False, "changed_files": 1, "head": {"sha": sha}}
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
