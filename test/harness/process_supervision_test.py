"""OS process-group identity and shutdown races need controlled child processes
rather than flaky daemon timing."""

import asyncio
import os
import select
import signal
import subprocess
import sys
import time
import unittest
from collections.abc import Awaitable, Callable, Sequence
from typing import Any, cast
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "python"))

import albedo_api  # noqa: E402
import albedo_cells  # noqa: E402
import albedo_proc  # noqa: E402
from albedo_plugins import run as plugin  # noqa: E402

LOOP = asyncio.new_event_loop()
asyncio.set_event_loop(LOOP)
albedo_proc.reap_stopped_safely(LOOP)
EVENTS: list[dict[str, object]] = []


StopJob = Callable[[str], Awaitable[dict[str, object] | None]]


def install(on_stop_job: Callable[[StopJob], None] | None = None) -> None:
    plugin.setup(
        albedo_api.PythonApi(
            version=1,
            loop=LOOP,
            host=lambda method, args: (_ for _ in ()).throw(
                RuntimeError("no host in tests")
            ),
            HostError=RuntimeError,
            capture=albedo_cells.background_capture,
            preview=albedo_cells.PREVIEW,
            send=EVENTS.append,
            on_shutdown=lambda close: None,
            background_handle=lambda _: None,
            on_stop_job=on_stop_job,
        )
    )


def run(coro: Any) -> Any:
    return LOOP.run_until_complete(coro)


def start(command: str, timeout: float = 300) -> plugin.Job:
    """Start a shell line as a job without waiting for it; supervision is the
    same for any program, and a shell makes descendants easy to arrange."""
    return plugin.start(["/bin/sh", "-c", command], timeout)


def quick(term: float = 0.01, kill: float = 0.02) -> Any:
    """Patch the ladder windows so a refusing group is tested without real waiting."""
    real = albedo_proc.terminate
    quick_term, quick_kill = term, kill

    async def patched(
        groups: Sequence[albedo_proc.Group], term: float = 0.0, kill: float = 0.0
    ) -> list[albedo_proc.Termination]:
        return await real(groups, quick_term, quick_kill)

    setattr(albedo_proc, "terminate", patched)  # noqa: B010
    return real


def wait(job: plugin.Job) -> Any:
    return run(job)


def present(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def pid_present(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def ready(job: plugin.Job, marker: str = "ready") -> None:
    """Wait for the job to print `marker`. A shell that has not yet run its
    first line cannot be said to refuse a signal or to have started a child, and
    how soon it runs one depends on the machine's load, not on the code."""
    deadline = time.monotonic() + 30
    while marker not in job.tail():
        assert time.monotonic() < deadline, f"job never printed {marker!r}"
        run(asyncio.sleep(0.01))


def pid_from(output: str) -> int:
    return int(output.strip().splitlines()[0])


class SupervisionTest(unittest.TestCase):
    def setUp(self) -> None:
        EVENTS.clear()
        install()

    def test_deadline_ends_the_whole_group(self) -> None:
        # The deadline must outlast the shell's first lines on a loaded machine,
        # so wait for the child's pid before relying on the deadline to end it.
        job = start("sleep 30 & echo $!; wait", timeout=2)
        ready(job, "\n")
        wait(job)
        self.assertTrue(job.timed_out)
        assert job.termination is not None and job.group is not None
        self.assertTrue(job.termination.gone)
        self.assertFalse(present(job.group.pgid))
        self.assertFalse(pid_present(pid_from(job.tail())))
        self.assertIn("deadline exceeded after 2s", job.tail())
        self.assertIn("terminated", job.tail())

    def test_command_exit_ends_descendants_that_hold_no_output(self) -> None:
        started = time.monotonic()
        job = start("sleep 30 >/dev/null 2>&1 & echo $!; exit 0", timeout=30)
        wait(job)
        grandchild = pid_from(job.tail())
        self.assertLess(time.monotonic() - started, 5)  # no wait for the deadline
        self.assertFalse(job.timed_out)
        assert job.termination is not None
        self.assertTrue(job.termination.gone)
        self.assertFalse(pid_present(grandchild))

    def test_command_exit_leaves_what_a_process_that_left_the_group_parents(
        self,
    ) -> None:
        # Like ssh with ControlPersist: a master forks its proxy, daemonizes out
        # of the job (setsid), and outlives it; the proxy stays in the group.
        # A plain background child is an orphan once the command ends.
        script = (
            "import os, sys, time\n"
            "if os.fork() == 0:\n"
            "    proxy = os.fork()\n"
            "    if proxy == 0:\n"
            "        os.execvp('sleep', ['sleep', '31'])\n"
            "    os.setsid()\n"
            "    print('proxy', proxy, 'master', os.getpid(), flush=True)\n"
            "    os.execvp('sleep', ['sleep', '32'])\n"
            "orphan = os.fork()\n"
            "if orphan == 0:\n"
            "    os.execvp('sleep', ['sleep', '33'])\n"
            "print('orphan', orphan, flush=True)\n"
            "time.sleep(0.5)\n"
        )
        job = plugin.start([sys.executable, "-c", script], 30)
        wait(job)
        pids = dict(zip(*[iter(job.tail().split())] * 2, strict=True))
        proxy, master, orphan = (
            int(pids[name]) for name in ("proxy", "master", "orphan")
        )
        self.addCleanup(os.kill, master, 9)
        self.addCleanup(os.kill, proxy, 9)
        ending, group = job.termination, job.group
        assert ending is not None and group is not None
        self.assertTrue(ending.gone, ending)
        self.assertIn("kept 1 that a process which left the group", ending.note)
        self.assertTrue(pid_present(proxy))
        self.assertTrue(pid_present(master))
        self.assertFalse(pid_present(orphan))
        # A stop or a deadline still ends everything in the group.
        self.assertTrue(run(albedo_proc.end(group)).gone)
        self.assertEqual(albedo_proc.live_members(group.pgid), [])

    def test_stop_escalates_and_is_retryable(self) -> None:
        job = start("trap '' TERM; echo ready; while :; do sleep 0.2; done", timeout=30)
        self.addCleanup(lambda: run(job.stop()))
        ready(job)  # the trap is installed before the first signal is sent
        self.assertIsNone(job.poll())  # still running
        ending = run(job.stop())
        self.assertTrue(ending.gone)
        self.assertEqual(ending.signals, ("SIGTERM", "SIGKILL"))
        self.assertIs(run(job.stop()), ending)  # a reached verdict is not re-run
        run(job)
        self.assertIn(job.id, plugin.retained)

    def test_surviving_group_stays_owned_and_is_surfaced(self) -> None:
        """A group that outlives KILL stays owned and is reported, not forgotten."""
        real = (
            albedo_proc.alive,
            albedo_proc.current,
            plugin.SHUTDOWN_TERM,
            plugin.SHUTDOWN_KILL,
            quick(),
        )

        def still_alive(group: albedo_proc.Group) -> bool:
            return True

        setattr(albedo_proc, "alive", still_alive)  # noqa: B010
        setattr(albedo_proc, "current", still_alive)  # noqa: B010
        plugin.SHUTDOWN_TERM, plugin.SHUTDOWN_KILL = 0.01, 0.02
        try:
            job = start("true")
            wait(job)
            assert job.termination is not None
            self.assertFalse(job.termination.gone)
            self.assertIn(job.id, plugin.active)  # surviving work stays owned
            self.assertNotIn(job.id, plugin.retained)
            self.assertIn("cleanup failed", job.tail())
            run(plugin.close())
        finally:
            (
                albedo_proc.alive,
                albedo_proc.current,
                plugin.SHUTDOWN_TERM,
                plugin.SHUTDOWN_KILL,
                albedo_proc.terminate,
            ) = real
        cleanup = [event for event in EVENTS if event.get("type") == "cleanup"]
        self.assertEqual(len(cleanup), 1)
        self.assertTrue(
            any(
                "SURVIVED" in failure
                for failure in cast("list[str]", cleanup[0]["failures"])
            )
        )

    def test_ladder_reports_gone_and_refuses_reuse(self) -> None:
        # A group this test made and reaped, not a guessed number: a guessed
        # pgid can belong to a live process on a host with a large pid range,
        # and terminate would signal it.
        ended = run(asyncio.create_subprocess_exec("true", start_new_session=True))
        run(ended.wait())
        gone = albedo_proc.Group(ended.pid)
        self.assertFalse(albedo_proc.alive(gone))
        ending = run(albedo_proc.terminate([gone]))
        self.assertEqual(ending[0].signals, ())
        self.assertTrue(ending[0].gone)
        leader = run(
            asyncio.create_subprocess_shell("sleep 30", start_new_session=True)
        )
        try:
            # Linux and Darwin both give a process an identity beyond its pid.
            self.assertIsNotNone(albedo_proc.leader_token(leader.pid))
            group = albedo_proc.Group(leader.pid, "not-the-leader-we-created")
            self.assertFalse(albedo_proc.alive(group))
            self.assertTrue(present(leader.pid))  # and it was left alone
        finally:
            run(albedo_proc.terminate([albedo_proc.Group(leader.pid)]))
            run(leader.wait())

    def test_stop_before_spawn_and_immediate_cancellation_keep_ownership(self) -> None:
        async def check() -> None:
            job = start("sleep 30")
            ending = await job.stop()
            await job
            self.assertTrue(ending.gone)
            if job.group is not None:
                self.assertFalse(present(job.group.pgid))
            self.assertNotIn(job.id, plugin.active)
            cancelled = start("sleep 30")
            cancelled.task.cancel()
            await asyncio.sleep(0)
            await cancelled.stop()
            if cancelled.group is not None:
                self.assertFalse(present(cancelled.group.pgid))
            self.assertNotIn(cancelled.id, plugin.active)

        run(check())

    def test_retrying_failed_cleanup_releases_quota(self) -> None:
        from unittest.mock import patch

        async def refused(
            groups: Sequence[albedo_proc.Group], *args: Any, **kwargs: Any
        ) -> list[albedo_proc.Termination]:
            return [
                albedo_proc.Termination(group.pgid, (), False, ("fixture refusal",))
                for group in groups
            ]

        job = start("true")
        with patch.object(albedo_proc, "terminate", side_effect=refused):
            wait(job)
        self.assertIn(job.id, plugin.active)
        self.assertTrue(run(job.stop()).gone)
        self.assertNotIn(job.id, plugin.active)
        self.assertTrue(cast("dict[str, object]", EVENTS[-1]["cleanup"])["gone"])

    def test_a_stop_request_reports_a_group_that_survived(self) -> None:
        """The daemon asks a kernel to stop a job it cannot reach itself, such as
        one on a remote kernel; a surviving group must not answer as stopped."""
        from unittest.mock import patch

        async def refused(
            groups: Sequence[albedo_proc.Group], *args: Any, **kwargs: Any
        ) -> list[albedo_proc.Termination]:
            return [
                albedo_proc.Termination(group.pgid, (), False, ("fixture refusal",))
                for group in groups
            ]

        handlers: list[StopJob] = []
        install(on_stop_job=handlers.append)
        [stop] = handlers
        job = start("echo ready; sleep 30", timeout=30)
        self.addCleanup(lambda: run(job.stop()))
        ready(job)
        with patch.object(albedo_proc, "terminate", side_effect=refused):
            answer = run(stop(job.id))
        self.assertFalse(answer["ok"], answer)
        self.assertIn("SURVIVED", answer["error"])
        self.assertIn("fixture refusal", answer["error"])
        self.assertEqual(run(stop(job.id)), {"ok": True})
        assert job.group is not None
        self.assertFalse(present(job.group.pgid))

    def test_helper_watchdog_terminates_native_code_even_if_alarm_was_ignored(
        self,
    ) -> None:
        helper = os.path.join(ROOT, "python", "albedo_signal.py")
        code = (
            f"import sys; sys.path.insert(0, {os.path.dirname(helper)!r})\n"
            "import ctypes, runpy, signal, albedo_proc\n"
            "signal.signal(signal.SIGALRM, signal.SIG_IGN)\n"
            # Scale the helper's timer and start it at the native hold so
            # interpreter startup cannot consume the alarm before the stall.
            "alarm_seconds = 0\n"
            "def arm(seconds):\n"
            "    global alarm_seconds\n"
            "    alarm_seconds = seconds\n"
            "signal.alarm = arm\n"
            "pause = ctypes.PyDLL(None).pause\n"
            "async def stuck(*args, **kwargs):\n"
            "    print('ready', flush=True)\n"
            "    signal.setitimer(signal.ITIMER_REAL, alarm_seconds / 15)\n"
            "    pause()\n"
            "albedo_proc.terminate = stuck\n"
            "sys.argv = ['helper', '{\"targets\": []}']\n"
            f"runpy.run_path({helper!r}, run_name='__main__')\n"
        )
        with subprocess.Popen(
            [sys.executable, "-c", code],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ) as process:
            assert process.stdout is not None
            try:
                readable, _, _ = select.select([process.stdout], [], [], 10)
                self.assertTrue(readable, "helper never reached the native stall")
                stdout, stderr = process.communicate(timeout=10)
                self.assertEqual(stdout, b"ready\n", stderr)
                self.assertEqual(process.returncode, -signal.SIGALRM, stderr)
            finally:
                process.kill()

    def test_start_token_reads_a_kernel_stat_line(self) -> None:
        line = (
            b"1234 (some cmd) S 1 1234 1234 0 -1 4194560 "
            b"1 0 0 0 5 3 0 0 20 0 3 0 987654 1 2"
        )
        self.assertEqual(albedo_proc.start_token(line), "987654")
        self.assertIsNone(albedo_proc.start_token(b"nonsense"))


class DarwinZombieGroupTest(unittest.TestCase):
    """macOS answers EPERM to a signal for a group that holds only zombies."""

    def test_eperm_with_no_live_member_is_a_gone_group(self) -> None:
        group = albedo_proc.Group(1)
        for members, expected in (([], False), ([7], True), (None, True)):
            with (
                self.subTest(members=members),
                mock.patch.object(albedo_proc.sys, "platform", "darwin"),
                mock.patch.object(os, "killpg", side_effect=PermissionError),
                mock.patch.object(albedo_proc, "live_members", return_value=members),
            ):
                self.assertEqual(albedo_proc.alive(group), expected)

    @unittest.skipUnless(sys.platform == "darwin", "reads Darwin's process list")
    def test_a_zombie_only_group_ends_without_the_process_table(self) -> None:
        script = (
            "import os, time\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
            "    os.setpgid(0, 0)\n"
            "    os._exit(0)\n"
            "print(pid, flush=True)\n"
            "time.sleep(60)\n"
        )
        parent = subprocess.Popen(
            [sys.executable, "-c", script], stdout=subprocess.PIPE, text=True
        )
        assert parent.stdout is not None
        self.addCleanup(parent.wait)
        self.addCleanup(parent.kill)
        self.addCleanup(parent.stdout.close)
        pgid = int(parent.stdout.readline())
        group = albedo_proc.Group(pgid)
        deadline = time.monotonic() + 10
        while albedo_proc.darwin_group(pgid) != [(pgid, True)]:
            self.assertLess(
                time.monotonic(), deadline, "the child never became a zombie"
            )
            time.sleep(0.01)
        with mock.patch.object(
            subprocess, "run", side_effect=subprocess.TimeoutExpired("ps", 0.5)
        ):
            self.assertEqual(albedo_proc.live_members(pgid), [])
            self.assertFalse(albedo_proc.alive(group))
            started = time.monotonic()
            ending = run(albedo_proc.terminate([group]))[0]
        self.assertTrue(ending.gone, ending)
        self.assertEqual(ending.note, "")
        self.assertLess(time.monotonic() - started, 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
