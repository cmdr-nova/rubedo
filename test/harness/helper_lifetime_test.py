"""Helper cleanup must not fail a hook or verifier on a host whose process table cannot be read."""

from __future__ import annotations

import os
import sys
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "priv", "python"))

import albedo_helper_lifetime  # noqa: E402
import albedo_proc  # noqa: E402


class AwaitStoppedTests(unittest.TestCase):
    def test_an_unreadable_process_table_ends_the_wait(self) -> None:
        with mock.patch.object(albedo_proc, "live_members", return_value=None):
            albedo_helper_lifetime.await_stopped(1)

    def test_a_group_that_keeps_a_live_member_is_reported(self) -> None:
        with mock.patch.object(albedo_proc, "live_members", return_value=[1]):
            with mock.patch.object(
                albedo_helper_lifetime.time, "monotonic", side_effect=[0.0, 3.0]
            ):
                with self.assertRaises(OSError):
                    albedo_helper_lifetime.await_stopped(1)

    def test_stopping_a_group_that_is_gone_is_not_an_error(self) -> None:
        with mock.patch.object(os, "killpg", side_effect=ProcessLookupError):
            albedo_helper_lifetime.stop(1)

    def test_stopping_a_darwin_zombie_only_group_ignores_eperm(self) -> None:
        with (
            mock.patch.object(albedo_helper_lifetime.sys, "platform", "darwin"),
            mock.patch.object(os, "killpg", side_effect=PermissionError),
            mock.patch.object(albedo_proc, "live_members", return_value=[]),
        ):
            albedo_helper_lifetime.stop(1)

    def test_stopping_a_live_group_that_returns_eperm_raises(self) -> None:
        with (
            mock.patch.object(albedo_helper_lifetime.sys, "platform", "darwin"),
            mock.patch.object(os, "killpg", side_effect=PermissionError),
            mock.patch.object(albedo_proc, "live_members", return_value=[1]),
        ):
            with self.assertRaises(PermissionError):
                albedo_helper_lifetime.stop(1)


class WaitTests(unittest.TestCase):
    def test_wait_observes_exit_without_reaping_leader(self) -> None:
        import subprocess

        with mock.patch.object(albedo_helper_lifetime.threading, "Thread"):
            commands = albedo_helper_lifetime.Commands()
        with (
            open(os.devnull, "rb") as devnull_in,
            open(os.devnull, "wb") as devnull_out,
        ):
            proc = commands.start(
                "exit 7",
                cwd=None,
                stdin=devnull_in,
                stdout=devnull_out,
                stderr=subprocess.STDOUT,
            )
            try:
                commands.wait(proc, 5.0)
                self.assertIsNone(proc.returncode)
            finally:
                commands.finish(proc)
            self.assertEqual(proc.returncode, 7)


if __name__ == "__main__":
    unittest.main()
