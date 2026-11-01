"""Record why CI cannot run live without a separate benchmark uid."""

import os
from pathlib import Path

from render import SCANNER


def observe(root):
    event = os.environ.get("TANGLED_PIPELINE_KIND", "")
    ref = os.environ.get("TANGLED_REF", os.environ.get("TANGLED_REF_NAME", ""))
    eligible = event == "manual" or (
        event == "push" and ref in ("main", "refs/heads/main")
    )
    reason = "event"
    if eligible:
        reason = (
            "no isolation"
            if os.environ.get("OPENROUTER_API_KEY")
            else "OPENROUTER_API_KEY unset"
        )
    status = {
        "provider": "openrouter",
        "model": os.environ["PERF_LIVE_MODEL"],
        "status": "skipped",
        "reason": reason,
    }
    # Verified in spindle microvm pipeline 3mzaovldyuw22: uid 970 has no
    # passwordless sudo. A same-uid gateway cannot protect the provider key.
    path = Path(root) / "live-status.json"
    SCANNER.write_json(path, status)
    print(f"live skipped: {reason}", flush=True)
    return path
