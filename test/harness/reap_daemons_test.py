"""The gate reaper must not signal processes outside its literal snapshot path.

Run the cleanup script against private sleepers: daemon E2E cannot safely
exercise a reaper that runs after those suites exit.
"""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class ReapDaemonsTests(unittest.TestCase):
    def test_snapshot_path_is_literal(self) -> None:
        script = Path(__file__).resolve().parents[1] / "reap-daemons.sh"
        with tempfile.TemporaryDirectory(prefix="reaper-test-") as directory:
            root = Path(directory)
            target = root / "snapshot.with+chars[1]"
            unrelated = root / "snapshotXwithhchars1"
            processes = [
                subprocess.Popen(
                    [
                        sys.executable,
                        "-c",
                        "import time; time.sleep(60)",
                        str(path / "daemon"),
                    ]
                )
                for path in (target, unrelated)
            ]
            try:
                result = subprocess.run(
                    [str(script), str(target)],
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIsNotNone(processes[0].poll(), result.stderr)
                self.assertIsNone(processes[1].poll(), result.stderr)
            finally:
                for process in processes:
                    if process.poll() is None:
                        process.terminate()
                    process.wait(timeout=5)

    def test_calling_process_may_name_a_path_under_the_snapshot(self) -> None:
        script = Path(__file__).resolve().parents[1] / "reap-daemons.sh"
        with tempfile.TemporaryDirectory(prefix="reaper-caller-") as directory:
            root = Path(directory)
            result = subprocess.run(
                [
                    sys.executable,
                    "-c",
                    "import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:3]))",
                    str(script),
                    str(root),
                    str(root / "launcher"),
                ],
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
