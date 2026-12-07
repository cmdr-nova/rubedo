"""Regression and property tests for fx-proc.

Covers Darwin P_WEXIT EPERM and ControlPersist reparenting.
"""

import asyncio
import ctypes
import os
import signal
import struct
import subprocess
import sys
import time
import unittest
from collections.abc import Callable, Sequence
from typing import Any
from unittest import mock

from hypothesis import given, settings
from hypothesis import strategies as st

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "test"))
sys.path.insert(0, os.path.join(ROOT, "python"))

import albedo_proc  # noqa: E402
import hypothesis_profiles  # noqa: E402

LOOP = asyncio.new_event_loop()
asyncio.set_event_loop(LOOP)
albedo_proc.reap_stopped_safely(LOOP)

P_WEXIT = 0x2000


def run(coro: Any) -> Any:
    return LOOP.run_until_complete(coro)


def pid_present(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def await_gone(pid: int, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while pid_present(pid):
        assert time.monotonic() < deadline, f"pid {pid} stayed alive"
        time.sleep(0.01)


def pack_kinfo_proc(pid: int, p_stat: int, p_flag: int) -> bytes:
    buf = bytearray(albedo_proc.KINFO_PROC_SIZE)
    struct.pack_into("=i", buf, 32, p_flag)
    buf[albedo_proc.KINFO_P_STAT] = p_stat
    struct.pack_into("=i", buf, albedo_proc.KINFO_P_PID, pid)
    return bytes(buf)


def fake_sysctl(records: Sequence[tuple[int, int, int]]) -> Callable[..., int]:
    payload = b"".join(pack_kinfo_proc(pid, stat, flag) for pid, stat, flag in records)

    def _sysctl(
        mib: Any, namelen: Any, oldp: Any, oldlenp: Any, newp: Any, newlen: Any
    ) -> int:
        size_ptr = oldlenp._obj
        if oldp is None:
            size_ptr.value = len(payload)
            return 0
        cap = size_ptr.value
        size_ptr.value = len(payload)
        if cap < len(payload):
            return -1
        ctypes.memmove(oldp, payload, len(payload))
        return 0

    return _sysctl


class DarwinExitEpermTest(unittest.TestCase):
    """Vent 86: Darwin killpg returns EPERM during group teardown (P_WEXIT)."""

    @given(
        records=st.lists(
            st.tuples(
                st.integers(min_value=2, max_value=99999),
                st.sampled_from([1, 2, 3, 4, albedo_proc.SZOMB]),
                st.sampled_from([0, 0x0004, P_WEXIT, P_WEXIT | 0x0004]),
            ),
            max_size=8,
        )
    )
    @settings(max_examples=hypothesis_profiles.cases(60))
    def test_darwin_group_marks_szomb_and_p_wexit_as_non_live(
        self, records: list[tuple[int, int, int]]
    ) -> None:
        with mock.patch.object(
            albedo_proc.LIBC, "sysctl", side_effect=fake_sysctl(records), create=True
        ):
            got = albedo_proc.darwin_group(12345)
        expected = [
            (pid, stat == albedo_proc.SZOMB or bool(flag & P_WEXIT))
            for pid, stat, flag in records
        ]
        self.assertEqual(got, expected)

    def test_p_wexit_group_with_eperm_is_treated_as_stopped(self) -> None:
        pgid = 54425
        group = albedo_proc.Group(pgid, leader="1795560000.000000", whole=True)
        with (
            mock.patch.object(albedo_proc.sys, "platform", "darwin"),
            mock.patch.object(
                albedo_proc.LIBC,
                "sysctl",
                side_effect=fake_sysctl([(pgid, 2, P_WEXIT | 0x0004)]),
                create=True,
            ),
            mock.patch.object(
                os, "killpg", side_effect=PermissionError(1, "Operation not permitted")
            ),
            mock.patch.object(
                albedo_proc, "leader_token", return_value="1795560000.000000"
            ),
            mock.patch.object(
                subprocess,
                "run",
                side_effect=AssertionError("must not fall back to ps"),
            ),
        ):
            self.assertEqual(albedo_proc.live_members(pgid), [])
            self.assertFalse(albedo_proc.alive(group))
            ending = run(albedo_proc.terminate([group], term=0.01, kill=0.02))[0]
        self.assertTrue(ending.gone, ending)

    def test_p_wexit_outlasting_grace_still_terminates_as_non_running(self) -> None:
        pgid = 31578
        group = albedo_proc.Group(pgid, leader="1795560000.000000", whole=True)
        # First alive() check sees a live member, then it enters P_WEXIT past grace.
        seq = [
            fake_sysctl([(pgid, 2, 0)]),
            fake_sysctl([(pgid, 2, P_WEXIT | 0x0004)]),
        ]
        calls = 0

        def stepped_sysctl(
            mib: Any, namelen: Any, oldp: Any, oldlenp: Any, newp: Any, newlen: Any
        ) -> int:
            nonlocal calls
            fn = seq[0] if calls == 0 else seq[-1]
            if oldp is not None:
                calls += 1
            return fn(mib, namelen, oldp, oldlenp, newp, newlen)

        kill_calls = 0

        def stepped_killpg(_pgid: int, _sig: int) -> None:
            nonlocal kill_calls
            kill_calls += 1
            if kill_calls <= 2:
                return None
            raise PermissionError(1, "Operation not permitted")

        with (
            mock.patch.object(albedo_proc.sys, "platform", "darwin"),
            mock.patch.object(
                albedo_proc.LIBC, "sysctl", side_effect=stepped_sysctl, create=True
            ),
            mock.patch.object(os, "killpg", side_effect=stepped_killpg),
            mock.patch.object(
                albedo_proc, "leader_token", return_value="1795560000.000000"
            ),
        ):
            ending = run(albedo_proc.terminate([group], term=0.01, kill=0.02))[0]
        self.assertTrue(ending.gone, ending)
        self.assertEqual(ending.note, "only non-running members remained")

    def test_eperm_with_reused_foreign_leader_is_gone(self) -> None:
        pgid = 60483
        group = albedo_proc.Group(pgid, leader="1795560000.000000", whole=True)
        with (
            mock.patch.object(albedo_proc.sys, "platform", "darwin"),
            mock.patch.object(
                albedo_proc.LIBC,
                "sysctl",
                side_effect=fake_sysctl([(pgid, 2, 0)]),
                create=True,
            ),
            mock.patch.object(
                os, "killpg", side_effect=PermissionError(1, "Operation not permitted")
            ),
            mock.patch.object(
                albedo_proc, "leader_token", return_value="1795569999.000000"
            ),
        ):
            self.assertFalse(albedo_proc.alive(group))

    @unittest.skipUnless(
        sys.platform == "darwin", "tests Darwin single-pid zombie state"
    )
    def test_single_zombie_pid_with_whole_false_is_not_alive(self) -> None:
        script = (
            "import os, time\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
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
        zpid = int(parent.stdout.readline())
        deadline = time.monotonic() + 5
        while True:
            st_group = albedo_proc.darwin_group(os.getpgid(parent.pid))
            if st_group and any(p == zpid and gone for p, gone in st_group):
                break
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)
        group = albedo_proc.Group(zpid, albedo_proc.leader_token(zpid), whole=False)
        self.assertFalse(albedo_proc.alive(group))
        ending = run(albedo_proc.terminate([group], term=0.01, kill=0.02))[0]
        self.assertTrue(ending.gone, ending)


class LinuxUnixDiagParserTest(unittest.TestCase):
    def test_parses_unix_diag_peer_and_stops_on_done_or_error(self) -> None:
        # SOCK_DIAG_BY_FAMILY (20) with udiag_ino=101 and UNIX_DIAG_PEER (2) -> 202
        attr = struct.pack("=HHI", 8, 2, 202)
        diag = (
            struct.pack("=IHHII", 40, 20, 0, 1, 0)
            + struct.pack("=BBBBIII", 1, 1, 1, 0, 101, 0, 0)
            + attr
        )
        done_msg = struct.pack("=IHHII", 16, 3, 0, 1, 0)
        peers: dict[int, int] = {}
        self.assertIs(albedo_proc._parse_linux_unix_peers(diag, peers), False)
        self.assertIs(albedo_proc._parse_linux_unix_peers(done_msg, peers), True)
        self.assertEqual(peers, {101: 202})

        err_msg = struct.pack("=IHHIIi", 20, 2, 0, 1, 0, -2)
        self.assertIsNone(albedo_proc._parse_linux_unix_peers(err_msg, {}))


class ControlPersistReparentTest(unittest.TestCase):
    """Vent 77: OpenSSH control_persist_detach() ProxyCommands stay alive."""

    def test_adopted_keeps_socketpair_proxy_reparented_to_pid_1_and_kills_orphan(
        self,
    ) -> None:
        if sys.platform == "linux" and albedo_proc._query_linux_unix_peers() is None:
            self.skipTest("kernel lacks AF_UNIX SOCK_DIAG (unix_diag)")
        script = (
            "import os, socket, sys, time\n"
            "sp0, sp1 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)\n"
            "os.set_inheritable(sp0.fileno(), True)\n"
            "os.set_inheritable(sp1.fileno(), True)\n"
            "proxy = os.fork()\n"
            "if proxy == 0:\n"
            "    sp0.close()\n"
            "    os.dup2(sp1.fileno(), 0)\n"
            "    os.dup2(sp1.fileno(), 1)\n"
            "    sp1.close()\n"
            "    os.execvp('sleep', ['sleep', '31'])\n"
            "orphan = os.fork()\n"
            "if orphan == 0:\n"
            "    sp0.close()\n"
            "    sp1.close()\n"
            "    os.execvp('sleep', ['sleep', '33'])\n"
            "mux = os.fork()\n"
            "if mux == 0:\n"
            "    sp1.close()\n"
            "    os.setsid()\n"
            "    os.execvp('sleep', ['sleep', '32'])\n"
            "sp0.close()\n"
            "sp1.close()\n"
            "print(os.getpid(), proxy, orphan, mux, flush=True)\n"
            "time.sleep(0.05)\n"
            "os._exit(0)\n"
        )
        proc = subprocess.Popen(
            [sys.executable, "-c", script],
            stdout=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        assert proc.stdout is not None
        pgid, proxy, orphan, mux = [int(x) for x in proc.stdout.readline().split()]
        proc.stdout.close()
        leader = albedo_proc.leader_token(pgid)
        proc.wait()
        self.addCleanup(
            lambda: os.kill(mux, signal.SIGKILL) if pid_present(mux) else None
        )
        self.addCleanup(
            lambda: os.kill(proxy, signal.SIGKILL) if pid_present(proxy) else None
        )
        self.addCleanup(
            lambda: os.kill(orphan, signal.SIGKILL) if pid_present(orphan) else None
        )

        deadline = time.monotonic() + 5
        while True:
            procs = albedo_proc.table() or []
            ppids = {p: pp for p, pp, _, _ in procs}
            pgids = {p: g for p, _, g, _ in procs}
            if (
                ppids.get(proxy, pgid) != pgid
                and ppids.get(orphan, pgid) != pgid
                and pgids.get(mux, pgid) != pgid
            ):
                break
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)

        group = albedo_proc.Group(pgid, leader, whole=True)
        ending = run(albedo_proc.end(group, leave_adopted=True))
        self.assertTrue(ending.gone, ending)
        self.assertTrue(pid_present(proxy), "reparented ProxyCommand was killed")
        self.assertTrue(pid_present(mux), "mux master died")
        await_gone(orphan)
        self.assertFalse(pid_present(orphan), "plain orphan survived")

        os.kill(mux, signal.SIGKILL)
        deadline = time.monotonic() + 5
        while pid_present(mux):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)
        ending2 = run(albedo_proc.end(group, leave_adopted=True))
        self.assertTrue(ending2.gone, ending2)
        await_gone(proxy)
        self.assertFalse(pid_present(proxy), "proxy survived after mux exited")

    def test_adopted_keeps_pipe_proxy_reparented_to_pid_1_and_kills_shared_stdout_orphan(  # noqa: E501
        self,
    ) -> None:
        script = (
            "import os, sys, time\n"
            "r_in, w_in = os.pipe()\n"
            "r_out, w_out = os.pipe()\n"
            "for fd in (r_in, w_in, r_out, w_out):\n"
            "    os.set_inheritable(fd, True)\n"
            "proxy = os.fork()\n"
            "if proxy == 0:\n"
            "    os.close(w_in)\n"
            "    os.close(r_out)\n"
            "    os.dup2(r_in, 0)\n"
            "    os.dup2(w_out, 1)\n"
            "    os.close(r_in)\n"
            "    os.close(w_out)\n"
            "    os.execvp('sleep', ['sleep', '31'])\n"
            "orphan = os.fork()\n"
            "if orphan == 0:\n"
            "    for fd in (r_in, w_in, r_out, w_out):\n"
            "        os.close(fd)\n"
            "    os.execvp('sleep', ['sleep', '33'])\n"
            "mux = os.fork()\n"
            "if mux == 0:\n"
            "    os.close(r_in)\n"
            "    os.close(w_out)\n"
            "    os.setsid()\n"
            "    os.execvp('sleep', ['sleep', '32'])\n"
            "for fd in (r_in, w_in, r_out, w_out):\n"
            "    os.close(fd)\n"
            "print(os.getpid(), proxy, orphan, mux, flush=True)\n"
            "time.sleep(0.05)\n"
            "os._exit(0)\n"
        )
        proc = subprocess.Popen(
            [sys.executable, "-c", script],
            stdout=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        assert proc.stdout is not None
        pgid, proxy, orphan, mux = [int(x) for x in proc.stdout.readline().split()]
        proc.stdout.close()
        leader = albedo_proc.leader_token(pgid)
        proc.wait()
        self.addCleanup(
            lambda: os.kill(mux, signal.SIGKILL) if pid_present(mux) else None
        )
        self.addCleanup(
            lambda: os.kill(proxy, signal.SIGKILL) if pid_present(proxy) else None
        )
        self.addCleanup(
            lambda: os.kill(orphan, signal.SIGKILL) if pid_present(orphan) else None
        )

        deadline = time.monotonic() + 5
        while True:
            procs = albedo_proc.table() or []
            ppids = {p: pp for p, pp, _, _ in procs}
            pgids = {p: g for p, _, g, _ in procs}
            if (
                ppids.get(proxy, pgid) != pgid
                and ppids.get(orphan, pgid) != pgid
                and pgids.get(mux, pgid) != pgid
            ):
                break
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)

        group = albedo_proc.Group(pgid, leader, whole=True)
        ending = run(albedo_proc.end(group, leave_adopted=True))
        self.assertTrue(ending.gone, ending)
        self.assertTrue(pid_present(proxy))
        self.assertTrue(pid_present(mux))
        await_gone(orphan)
        self.assertFalse(pid_present(orphan))

        ending_force = run(albedo_proc.end(group, leave_adopted=False))
        self.assertTrue(ending_force.gone, ending_force)
        await_gone(proxy)
        self.assertFalse(pid_present(proxy))


if __name__ == "__main__":
    unittest.main(verbosity=2)
