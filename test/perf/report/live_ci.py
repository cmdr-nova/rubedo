"""Run the live observation as perf-agent and record it; live never gates."""

import os
import subprocess

from ci import commit, measuring
from live import observe


def main():
    with measuring() as (root, _shared, sandbox, runner_env):
        status = observe(root, sandbox, runner_env)
        if not os.environ.get("WISP_APP_PASSWORD"):
            print("publish skipped: WISP_APP_PASSWORD is unset", flush=True)
            return
        # The record call carries the password in its environment, never argv.
        result = root / "live.json"
        subprocess.run(
            [
                "python3",
                "test/perf/report/publish.py",
                "live",
                str(status),
                *(["--result", str(result)] if result.exists() else []),
                "--commit",
                commit(),
                "--ref",
                os.environ.get(
                    "TANGLED_REF", os.environ.get("TANGLED_REF_NAME", "local")
                ),
                "--event",
                os.environ.get("TANGLED_PIPELINE_KIND", "manual"),
            ],
            check=True,
        )


if __name__ == "__main__":
    main()
