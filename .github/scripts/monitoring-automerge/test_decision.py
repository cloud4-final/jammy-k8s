import unittest

from decision import decision, protected_resources


class DecisionTest(unittest.TestCase):
    def test_manual_lane(self):
        self.assertEqual(decision("manual", ["deploy/monitoring/Chart.yaml"], False),
                         "manual: lane manual")

    def test_auto_monitoring_only(self):
        self.assertEqual(decision("auto", ["deploy/monitoring/Chart.yaml"], False),
                         "would-merge")

    def test_auto_outside_monitoring(self):
        self.assertEqual(decision("auto", ["README.md"], False),
                         "manual: paths outside deploy/monitoring")

    def test_auto_cluster_role_added(self):
        before = protected_resources("")
        after = protected_resources("kind: ClusterRole\nmetadata:\n  name: new-role\n")
        self.assertEqual(decision("auto", ["deploy/monitoring/templates/rbac.yaml"],
                                  before != after),
                         "manual: protected resources added or removed")
