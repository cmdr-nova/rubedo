"""Run the replay gate once, render and publish, then report its exit status."""

import json
import os
from pathlib import Path
import subprocess
import tempfile

from render import SCANNER, build, read_result, write_file
from live import observe
from publish import SITE

WISP = "github:WaveringAna/wisp.place-monorepo/c85fdc2ff4568018defcb05c08adfc527918144c#wispctl"


def main():
    os.environ["ALBEDO_NO_BROWSER"] = "1"
    subprocess.run(
        ["python3", "-m", "unittest", "discover", "-s", "test/perf", "-p", "*_test.py"],
        check=True,
    )
    subprocess.run(["python3", "test/perf/report/report_test.py"], check=True)
    with tempfile.TemporaryDirectory(prefix="albedo-perf-ci-") as temporary:
        root = Path(temporary)
        subprocess.run(
            ["go", "-C", "cli", "build", "-o", "bin/albedo", "./cmd/albedo"], check=True
        )
        snapshot = subprocess.check_output(
            ["test/snapshot-daemon.sh", str(root / "daemon")], text=True
        ).strip()
        os.environ["ALBEDO_TEST_DAEMON"] = snapshot
        result_path = root / "results.json"
        measurement = subprocess.run(
            [
                "python3",
                "test/perf/run.py",
                "--mode",
                "replay",
                "--runs",
                "5",
                "--out",
                str(result_path),
                "--baseline",
                SITE + "/data/main/latest.json",
            ]
        )
        if not result_path.exists():
            raise SystemExit(measurement.returncode or 1)
        result = read_result(result_path)
        live_status = observe(root)
        # Logs remain useful on fork PRs where no site can be published.
        SCANNER.check(result, label="pipeline result")
        print(json.dumps(result, indent=2), flush=True)
        site = root / "site"
        data = site / "data/runs" / f"{result['commit']}.json"
        data.parent.mkdir(parents=True)
        write_file(data, result_path.read_bytes())
        status_path = site / f"data/live-status/{result['commit']}.json"
        status_path.parent.mkdir(parents=True)
        write_file(status_path, live_status.read_bytes())
        live_result = root / "live.json"
        if live_result.exists():
            live_data = site / f"data/live/{result['commit']}.json"
            live_data.parent.mkdir(parents=True)
            write_file(live_data, live_result.read_bytes())
        build(site)
        publication = 0
        if os.environ.get("WISP_APP_PASSWORD"):
            publish_args = ["--live-status", str(live_status)]
            if live_result.exists():
                publish_args.extend(["--live", str(live_result)])
            publication = subprocess.run(
                [
                    "nix",
                    "shell",
                    WISP,
                    "-c",
                    "python3",
                    "test/perf/report/publish.py",
                    str(result_path),
                    *publish_args,
                ]
            ).returncode
        else:
            print("publish skipped: WISP_APP_PASSWORD is unset", flush=True)
        # Neither a successful deploy nor an unavailable publisher can hide red.
        raise SystemExit(
            measurement.returncode or (result["verdict"] != "pass") or publication
        )


if __name__ == "__main__":
    main()
