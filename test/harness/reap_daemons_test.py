"""The gate reaper must not signal processes outside its literal snapshot path.

Run the cleanup script against private sleepers: daemon E2E cannot safely
exercise a reaper that runs after those suites exit.
"""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from snapshot_processes import unpack_darwin_argv, uses_snapshot  # noqa: E402


class ReapDaemonsTests(unittest.TestCase):
    def test_snapshot_path_is_literal(self) -> None:
        script = Path(__file__).resolve().parents[1] / "reap-daemons.sh"
        with tempfile.TemporaryDirectory(prefix="reaper-test-") as directory:
            root = Path(directory)
            target = root / "snapshot.with+chars[1]"
            unrelated = root / "snapshotXwithhchars1"
            processes = []
            for path in (target, unrelated):
                path.mkdir()
                worker = path / "worker.py"
                worker.write_text("import time; time.sleep(60)\n")
                processes.append(subprocess.Popen([sys.executable, "-u", str(worker)]))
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

    def test_observer_naming_snapshot_script_survives_reaping(self) -> None:
        script = Path(__file__).resolve().parents[1] / "reap-daemons.sh"
        with tempfile.TemporaryDirectory(prefix="reaper-observer-") as directory:
            root = Path(directory)
            target = root / "albedo" / "priv" / "python" / "albedo_kernel.py"
            target.parent.mkdir(parents=True)
            target.write_text("import time; time.sleep(60)\n")
            workload = subprocess.Popen([sys.executable, "-u", str(target)])
            observer = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(60)", str(target)]
            )
            try:
                result = subprocess.run(
                    [str(script), str(root)],
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIsNotNone(workload.poll(), result.stderr)
                self.assertIsNone(observer.poll(), result.stderr)
            finally:
                for process in (workload, observer):
                    if process.poll() is None:
                        process.terminate()
                    process.wait(timeout=5)

    def test_darwin_process_arguments_exclude_environment(self) -> None:
        encoded = (
            struct.pack("i", 3)
            + b"/opt/python\0\0python\0/bin/a script.py\0\0ENV=/snapshot/daemon\0"
        )
        self.assertEqual(
            unpack_darwin_argv(encoded), [b"python", b"/bin/a script.py", b""]
        )

    def test_beam_application_arguments_do_not_set_its_code_path(self) -> None:
        command = [b"/opt/erlang/bin/beam.smp", b"-noshell"]
        code_path = [b"-pa", b"/snapshot/albedo/ebin"]
        self.assertTrue(uses_snapshot(command + code_path, (b"/snapshot/",)))
        self.assertFalse(
            uses_snapshot(command + [b"-extra"] + code_path, (b"/snapshot/",))
        )
