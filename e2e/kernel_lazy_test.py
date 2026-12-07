"""Lazy kernels: a turn holds no Python kernel until its first tool call."""

import json
import subprocess
import threading
import time
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    exclusive,
    exclusive_class,
    has_note,
    is_note,
    prompt_text,
    python,
    text,
)
from kernel_support import editable_daemon

IDLE_SECONDS = 2


def kernels(home: Path) -> list[int]:
    """Pids of the kernels whose run directory is under this daemon's home."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if "albedo_kernel.py" in line and f"{home}/run/" in line
    ]


def wait_until(predicate: Callable[[], object], timeout: float = 20) -> object:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.05)
    return predicate()


def inputs(record: dict[str, Any]) -> list[dict[str, Any]]:
    return record["request"]["input"]


# exclusive: lazy kernels and the idle timeout are daemon-wide, and the tests
# count every kernel the daemon runs
@exclusive_class
class KernelLazyTests(unittest.TestCase):
    launch_gate: Path
    launch_waiting: Path
    launch_release: int

    def setUp(self) -> None:
        self.model_gate = threading.Event()
        self.model_waiting = threading.Event()
        self.cells: dict[str, str] = {}
        self.follow: dict[str, list[tuple[bool, str]]] = {}
        self.call_id: str | None = None
        self.cell_timeout_ms: int | None = None

        def script(request: dict[str, Any]) -> Reply:
            last = request["input"][-1]
            prompt = prompt_text(request)
            if last.get("role") == "user" and not is_note(last):
                if prompt in self.cells:
                    reply = python(self.cells[prompt], timeout_ms=self.cell_timeout_ms)
                    reply.call_id = self.call_id
                    return reply
                if prompt.startswith("wait for the model"):
                    self.model_waiting.set()
                    self.model_gate.wait(60)
                    return text("waited")
            outputs = [
                item
                for item in request["input"]
                if item.get("type") == "function_call_output"
            ]
            follow = self.follow.get(prompt, [])
            if prompt in self.cells and len(outputs) <= len(follow):
                # Each follow-up cell waits on the model first when asked to.
                wait, code = follow[len(outputs) - 1] if outputs else (False, None)
                if code is not None:
                    if wait:
                        self.model_waiting.set()
                        self.model_gate.wait(60)
                    return python(code)
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

    def start(
        self,
        slow_marker: Path | None = None,
        crash_marker: Path | None = None,
        **env: str,
    ) -> Albedo:
        def prepare(app: Albedo) -> None:
            # The spare pool stays off unless a test asks for it: the edited
            # kernel scripts below run only in a kernel booted cold, and the
            # idle reap counts kernel processes.
            app.env.update(
                {
                    "ALBEDO_TEST_TIME_SCALE": "100",
                    "ALBEDO_IDLE_SECONDS": str(IDLE_SECONDS),
                    "ALBEDO_KERNEL_SPARES": "0",
                    **env,
                }
            )
            if slow_marker is not None or crash_marker is not None:
                launcher, bundle = editable_daemon(app.root)
                kernel = bundle / "albedo_kernel.py"
                prelude = "import os as _os, sys as _sys, time as _time\n"
                if slow_marker is not None:
                    # A kernel booted while the marker exists waits for its
                    # removal, so the test decides when the boot ends.
                    prelude += (
                        f"_gate = _time.monotonic() + 120\n"
                        f"while _os.path.exists({str(slow_marker)!r}) and "
                        "_time.monotonic() < _gate:\n"
                        "    _time.sleep(0.05)\n"
                    )
                if crash_marker is not None:
                    prelude += (
                        f"if _os.path.exists({str(crash_marker)!r}):\n"
                        "    _sys.exit(3)\n"
                    )
                kernel.write_text(prelude + kernel.read_text())
                app.env.update(ALBEDO_DAEMON=str(launcher))

        app = Albedo(self.provider, protocol="responses", prepare=prepare)
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app

    def turn(self, app: Albedo, session: str, prompt: str) -> None:
        app.prompt(session, prompt).close()
        app.idle(session)

    def test_text_turns_and_model_waits_hold_no_kernel(self) -> None:
        app = self.start()
        existing = set(kernels(app.home))
        session = app.session()
        cursor = app.stream_page(session)
        self.turn(app, session, "just talk")
        self.assertEqual(set(kernels(app.home)) - existing, set())

        self.cells["remember"] = "answer = 7\nrows = [1, 2, 3]"
        self.turn(app, session, "remember")
        # The scaled idle window may already have released the kernel the cell
        # opened, so it is counted by the state its release saved.
        # Nothing ran before, so the first kernel has no namespace to call lost.
        self.assertFalse(
            any(is_note(item) for item in inputs(self.provider.requests[-1])),
            inputs(self.provider.requests[-1]),
        )
        self.assertTrue(
            wait_until(lambda: not set(kernels(app.home)) - existing),
            "idle kernel outlived its limit",
        )
        # The cell's kernel held the namespace: its release saved it.
        self.assertTrue((app.home / "kernels" / f"{session}.state").exists())

        app.prompt(session, "wait for the model").close()
        self.assertTrue(self.model_waiting.wait(30))
        time.sleep(0.5)
        self.assertEqual(
            set(kernels(app.home)) - existing,
            set(),
            "a turn waiting on its model must not hold a kernel",
        )
        self.model_gate.set()
        app.idle(session)

        self.cells["recall"] = "print('recalled', answer, rows)"
        self.turn(app, session, "recall")
        after = inputs(self.provider.requests[-1])
        self.assertTrue(
            any("recalled 7 [1, 2, 3]" in item.get("output", "") for item in after),
            after,
        )
        # The restore lost nothing, so the model is told nothing.
        notices = [
            json.dumps(item)
            for item in after
            if item.get("role") == "user" and has_note(json.dumps(item))
        ]
        self.assertEqual(notices, [], after)
        # Nor the stream: a release that saved everything and the restore that
        # brought it back are routine between turns.
        streamed = [
            event["data"]["text"]
            for event in app.stream_page(session, cursor)["events"]
            if event.get("type") == "note"
        ]
        self.assertFalse(any("python kernel" in note for note in streamed), streamed)

    # exclusive: boots with the sweep's idle release pushed back
    @exclusive
    def test_a_watched_session_still_releases_its_idle_kernel(self) -> None:
        # An open TUI or web view streams the session; a turn ending while it
        # watches still starts the idle wait. The sweep's own idle release is
        # pushed past the test so only that wait can release.
        app = self.start(ALBEDO_IDLE_SECONDS="400")
        existing = set(kernels(app.home))
        session = app.session()
        stream = app.api(
            f"/sessions/{session}/events", headers={"Accept": "text/event-stream"}
        )
        self.addCleanup(stream.close)
        next(line for line in stream if line.startswith(b"data: "))

        self.cells["remember"] = "answer = 7"
        self.turn(app, session, "remember")
        self.assertTrue(
            wait_until(lambda: not set(kernels(app.home)) - existing),
            "a watched idle session kept its kernel",
        )
        self.assertFalse(stream.isclosed())
        self.assertTrue((app.home / "kernels" / f"{session}.state").exists())

    def test_a_kernel_whose_workspace_was_removed_is_still_released(self) -> None:
        # A worktree deleted under an idle session: saving the namespace
        # before the release must not need the kernel's working directory.
        app = self.start()
        existing = set(kernels(app.home))
        session = app.session()
        self.cells["drop the workspace"] = (
            "import os, shutil\nanswer = 7\nshutil.rmtree(os.getcwd())"
        )
        self.turn(app, session, "drop the workspace")
        self.assertTrue(
            wait_until(lambda: not set(kernels(app.home)) - existing),
            "a kernel whose workspace was removed was kept",
        )
        self.assertTrue((app.home / "kernels" / f"{session}.state").exists())

    # exclusive: boots with a kernel budget of 0
    @exclusive
    def test_a_restore_with_no_variables_says_nothing_unless_it_lost_one(self) -> None:
        # Pressed (a budget of 0), so the idle sweep releases the kernel that
        # holds a generator it cannot save; unpressed it would keep that kernel.
        app = self.start(ALBEDO_KERNEL_BUDGET_MB="0")
        existing = set(kernels(app.home))
        session = app.session()

        def released_then(prompt: str, code: str) -> list[str]:
            self.assertTrue(
                wait_until(lambda: not set(kernels(app.home)) - existing),
                "idle kernel outlived its limit",
            )
            self.cells[prompt] = code
            self.turn(app, session, prompt)
            return [
                str(item.get("content"))
                for item in inputs(self.provider.requests[-1])
                if is_note(item)
            ]

        self.cells["print only"] = "print('nothing to keep')"
        self.turn(app, session, "print only")
        # Saved with no variables and nothing missed: a lossless restore.
        self.assertEqual(released_then("again", "print('again')"), [])
        # Saved with no variables but one it could not keep: still a loss.
        self.cells["unpicklable"] = "stream = (n for n in range(2))"
        self.turn(app, session, "unpicklable")
        notes = released_then("after the generator", "print('after')")
        self.assertEqual(len(notes), 1, notes)
        self.assertIn("stream", notes[0])

    # exclusive: boots an edited kernel bundle
    @exclusive
    def test_interrupt_while_the_kernel_starts_runs_no_cell(self) -> None:
        slow = Path("/tmp") / f"albedo-slow-{time.monotonic_ns()}"
        self.addCleanup(lambda: slow.unlink(missing_ok=True))
        app = self.start(slow_marker=slow)
        session = app.session()
        written = app.workspace / "written"
        self.cells["write"] = f"open({str(written)!r}, 'w').write('x')"
        slow.touch()
        start = len(self.provider.requests)
        with app.prompt(session, "write") as response:
            input_id = json.load(response)["id"]
        self.assertTrue(wait_until(lambda: len(self.provider.requests) > start))
        with app.api(f"/sessions/{session}?tail=0") as response:
            captured = json.load(response)
        # The cell is now waiting on the slow kernel.
        time.sleep(0.5)
        app.api(
            f"/sessions/{session}/interrupt",
            {
                "run_id": captured["status"]["run_id"],
                "through_input_order": captured["input_order"],
            },
        ).close()

        def receipt() -> dict[str, Any]:
            with app.api(f"/sessions/{session}/inputs/{input_id}") as response:
                return json.load(response).get("turn") or {}

        # The run ends while the kernel it was waiting on is still held at
        # its gate, not when that kernel starts.
        self.assertTrue(
            wait_until(lambda: receipt().get("state") == "interrupted", timeout=30),
            "the interrupted run waited for its kernel to start",
        )
        # The session prepares until its kernel is up, so release the boot
        # before waiting for it to rest. The next turn's cell runs once the
        # kernel is up, after anything the cancelled turn could still have
        # queued there.
        slow.unlink()
        app.idle(session)
        self.cells["after"] = "print('after', 6 * 7)"
        self.turn(app, session, "after")
        self.assertFalse(written.exists(), "a cancelled turn ran its cell")
        self.assertTrue(
            any(
                "after 42" in item.get("output", "")
                for item in inputs(self.provider.requests[-1])
            )
        )

    # exclusive: boots with the spare pool on
    @exclusive
    def test_a_long_model_wait_mid_turn_releases_and_restores_the_kernel(self) -> None:
        # A zero memory budget is constant pressure, under which a long model
        # wait releases the kernel; the time scale makes the 3 s rest 30 ms.
        app = self.start(ALBEDO_KERNEL_BUDGET_MB="0", ALBEDO_KERNEL_SPARES="1")
        session = app.session()
        place = app.workspace / "place"
        place.mkdir()
        # Time scale 100 shrinks the 60 s default cell timeout to 600 ms,
        # racing two Python subprocess spawns plus the 300 ms sleep below.
        self.cell_timeout_ms = 3_600_000
        self.call_id = "fixture-" + "provider-state-" * 200
        self.cells["work"] = (
            f"import os\nanswer = 7\nos.chdir({str(place)!r})\n"
            f"kept_cell = {session + '/' + self.call_id!r}\n"
            "finished = run(sys.executable, '-c', \"print(123)\")\n"
            "await finished\n"
            "pending = run(sys.executable, '-c', \"import time; time.sleep(.3); "
            'print(456)")\n'
            "await pending\n"
            "print('retained marker')"
        )
        self.follow["work"] = [
            (
                True,
                (
                    "print('kept', answer, os.getcwd())\n"
                    "assert 'retained marker' in output.read(kept_cell)\n"
                    "assert finished is jobs[finished.id] and pending is "
                    "jobs[pending.id]\n"
                    "assert '123' in finished.read() and '456' in pending.read()"
                ),
            ),
            (False, "print('again', answer)"),
        ]

        def kernel_state() -> str:
            with app.api(f"/sessions/{session}?tail=0") as response:
                return json.load(response)["kernel"]["state"]

        app.prompt(session, "work").close()
        self.assertTrue(self.model_waiting.wait(30))
        self.assertTrue(
            wait_until(lambda: kernel_state() == "none"),
            "a turn waiting on its model past the rest time kept its kernel",
        )
        self.model_gate.set()
        app.idle(session)
        outputs = [
            item.get("output", "")
            for item in inputs(self.provider.requests[-1])
            if item.get("type") == "function_call_output"
        ]
        self.assertTrue(any("kept 7" in output for output in outputs), outputs)
        self.assertTrue(
            any(
                f"{place.resolve()}" in output or str(place) in output
                for output in outputs
            ),
            outputs,
        )
        self.assertTrue(any("again 7" in output for output in outputs), outputs)
        self.assertFalse(
            any(is_note(item) for item in inputs(self.provider.requests[-1]))
        )
        self.assertFalse(
            any(
                "AssertionError" in output or "Traceback" in output
                for output in outputs
            ),
            outputs,
        )

    def test_an_unsavable_value_keeps_the_kernel_during_model_and_idle_waits(
        self,
    ) -> None:
        app = self.start()
        session = app.session()
        self.cells["keep a generator"] = (
            "stream = (n for n in range(2))\npid = os.getpid()\nprint('stream ready')"
        )
        self.follow["keep a generator"] = [
            (True, "assert os.getpid() == pid\nassert next(stream) == 0")
        ]
        app.prompt(session, "keep a generator").close()
        self.assertTrue(self.model_waiting.wait(30))
        state = app.home / "kernels" / f"{session}.state"
        self.assertTrue(wait_until(state.exists))
        self.model_gate.set()
        app.idle(session)
        # Idle sweeps must keep the same unsavable namespace too.
        time.sleep(1)
        self.cells["check generator"] = (
            "assert os.getpid() == pid\nassert next(stream) == 1\nprint('stream kept')"
        )
        self.turn(app, session, "check generator")
        request = inputs(self.provider.requests[-1])
        self.assertFalse(any(is_note(item) for item in request), request)
        self.assertTrue(
            any("stream kept" in item.get("output", "") for item in request), request
        )
        self.assertFalse(
            any("AssertionError" in item.get("output", "") for item in request), request
        )

    # exclusive: boots an edited kernel bundle
    @exclusive
    def test_a_kernel_that_dies_while_starting_fails_only_its_call(self) -> None:
        crash = Path("/tmp") / f"albedo-crash-{time.monotonic_ns()}"
        self.addCleanup(lambda: crash.unlink(missing_ok=True))
        app = self.start(crash_marker=crash)
        session = app.session()
        self.cells["boom"] = "print('ran', 6 * 7)"
        crash.touch()
        self.turn(app, session, "boom")
        outputs = [
            item.get("output", "")
            for item in inputs(self.provider.requests[-1])
            if item.get("type") == "function_call_output"
        ]
        self.assertEqual(len(outputs), 1, outputs)
        self.assertIn("could not start the session python kernel", outputs[0])
        self.assertNotIn("ran 42", outputs[0])
        crash.unlink()
        self.cells["again"] = "print('ran', 6 * 7)"
        self.turn(app, session, "again")
        self.assertTrue(
            any(
                "ran 42" in item.get("output", "")
                for item in inputs(self.provider.requests[-1])
            )
        )

    def test_a_kernel_lost_mid_turn_is_replaced_at_the_next_call(self) -> None:
        app = self.start()
        session = app.session()
        self.cells["die"] = "import os, signal; os.kill(os.getpid(), signal.SIGTERM)"
        self.follow["die"] = [(False, "print('again', 6 * 7)")]
        self.turn(app, session, "die")
        request = inputs(self.provider.requests[-1])
        outputs = [
            item.get("output", "")
            for item in request
            if item.get("type") == "function_call_output"
        ]
        self.assertEqual(len(outputs), 2, outputs)
        self.assertIn("kernel lost", outputs[0])
        self.assertIn("again 42", outputs[1])
        self.assertTrue(
            any(
                "python kernel got reset and all variables are lost (received SIGTERM)"
                in str(item.get("content"))
                for item in request
            ),
            request,
        )


if __name__ == "__main__":
    unittest.main()
