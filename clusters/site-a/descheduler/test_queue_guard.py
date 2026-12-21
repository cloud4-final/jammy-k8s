import io
import json
import os
import unittest
from unittest.mock import patch
from urllib.error import URLError
from urllib.parse import parse_qs, urlparse

import queue_guard


HEALTHY = {"raw-a1": 0, "raw-a2": 0}
POLICY = "values:\n  - portal-web\n  - processor\n  - operator-dashboard\n"


class QueueGuardTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, {
            "PROCESSOR_MAX_QUEUE_PER_STREAM": "0",
            "PROCESSOR_MAX_ACK_PENDING_PER_STREAM": "1",
        })
        env.start()
        self.addCleanup(env.stop)

    def test_healthy_queues_keep_policy(self):
        reason = queue_guard.processor_block_reason(lambda _: {**HEALTHY})
        self.assertIsNone(reason)
        self.assertEqual(queue_guard.pick_policy(POLICY, reason), POLICY)

    def test_backlog_removes_only_processor_from_policy(self):
        reason = queue_guard.processor_block_reason(lambda _: {**HEALTHY, "raw-a1": 2})
        self.assertIn("num_pending exceeds", reason)
        self.assertEqual(
            queue_guard.pick_policy(POLICY, reason),
            "values:\n  - portal-web\n  - operator-dashboard\n",
        )

    def test_ack_pending_boundary(self):
        for ack_count in (1, 2):
            with self.subTest(ack_count=ack_count):
                def sample(metric):
                    return {**HEALTHY, "raw-a2": ack_count if metric.endswith("ack_pending") else 0}

                reason = queue_guard.processor_block_reason(sample)
                if ack_count == 1:
                    self.assertIsNone(reason)
                else:
                    self.assertIn("num_ack_pending exceeds", reason)

    def test_unavailable_metrics_fail_closed(self):
        with patch.object(queue_guard, "urlopen", side_effect=URLError("offline")):
            reason = queue_guard.processor_block_reason()
        self.assertIn("unavailable", reason)
        self.assertNotIn("  - processor\n", queue_guard.pick_policy(POLICY, reason))

    def test_missing_duplicate_and_nonfinite_samples_fail_closed(self):
        def row(stream, value):
            return {"metric": {"stream_name": stream}, "value": [0, value]}

        test_cases = (
            [row("raw-a1", "0")],
            [row("raw-a1", "0"), row("raw-a1", "0")],
            [row("raw-a1", "0"), row("raw-a2", "NaN")],
        )
        for rows in test_cases:
            with self.subTest(rows=rows):
                response = {"status": "success", "data": {"result": rows}}
                with patch.object(queue_guard, "urlopen", return_value=io.StringIO(json.dumps(response))) as request:
                    self.assertIn("unavailable", queue_guard.processor_block_reason())
                query = parse_qs(urlparse(request.call_args.args[0]).query)["query"][0]
                self.assertIn("timestamp(", query)
                self.assertIn(">= time() - 60", query)

    def test_ambiguous_or_missing_selector_causes_job_failure(self):
        for policy in ("values: [processor]", POLICY + "  - processor\n"):
            with self.subTest(policy=policy), self.assertRaises(ValueError):
                queue_guard.pick_policy(policy, "unavailable")


if __name__ == "__main__":
    unittest.main()
