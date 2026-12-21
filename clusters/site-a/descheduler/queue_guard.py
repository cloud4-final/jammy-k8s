"""Choose whether this Descheduler run may evict Site A processor Pods."""

import json
import math
import os
from pathlib import Path
import re
from urllib.parse import urlencode
from urllib.request import urlopen


METRICS_URL = "http://vm.monitoring.svc:8428/api/v1/query"
STREAMS = {"raw-a1", "raw-a2"}
PROCESSOR_SELECTOR = re.compile(r"^ +-[ \t]+processor[ \t]*\n", re.MULTILINE)


def queue_samples(metric):
    selector = (
        f'{metric}{{site="jammy-a",consumer_name="processor",'
        'stream_name=~"raw-a1|raw-a2"}'
    )
    query = f"max by (stream_name) ({selector} and timestamp({selector}) >= time() - 60)"
    with urlopen(f"{METRICS_URL}?{urlencode({'query': query})}", timeout=4) as response:
        body = json.load(response)
    if body.get("status") != "success":
        raise ValueError("VictoriaMetrics query failed")
    rows = body["data"]["result"]
    values = {row["metric"]["stream_name"]: float(row["value"][1]) for row in rows}
    if len(rows) != len(STREAMS) or values.keys() != STREAMS or not all(
        math.isfinite(value) and value >= 0 for value in values.values()
    ):
        raise ValueError("missing, stale, or invalid processor queue metrics")
    return values


def processor_block_reason(sample=queue_samples):
    checks = (
        ("jetstream_consumer_num_pending", "PROCESSOR_MAX_QUEUE_PER_STREAM"),
        ("jetstream_consumer_num_ack_pending", "PROCESSOR_MAX_ACK_PENDING_PER_STREAM"),
    )
    for metric, setting in checks:
        try:
            limit = int(os.environ[setting])
            if limit < 0:
                raise ValueError("negative queue limit")
            values = sample(metric)
        except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError) as error:
            return f"{metric} unavailable ({type(error).__name__})"
        over_limit = {stream: count for stream, count in values.items() if count > limit}
        if over_limit:
            return f"{metric} exceeds {limit}: {over_limit}"
    return None


def pick_policy(original, block_reason):
    # The pinned chart renders the processor as one string in the shared selector.
    # If that changes, abort the job instead of risking processor eviction on a bad fallback.
    fallback, replacements = PROCESSOR_SELECTOR.subn("", original)
    if replacements != 1:
        raise ValueError("expected exactly one processor entry in the Descheduler policy")
    return fallback if block_reason else original


def main():
    original = Path("/policy-dir/policy.yaml").read_text(encoding="utf-8")
    reason = processor_block_reason()
    selected = pick_policy(original, reason)
    Path("/selected-policy/policy.yaml").write_text(selected, encoding="utf-8")
    print(f"Processor eviction skipped: {reason}" if reason else "Processor eviction eligible")


if __name__ == "__main__":
    main()
