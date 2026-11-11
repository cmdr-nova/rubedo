"""Catch lost review evidence and resource leaks after failed manual reviews.

Daemon E2E does not run this kernel-only browser owner or the seed builder.
Fake the external tools to force failures without starting browsers or daemons.
"""

import asyncio
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

UX = Path(__file__).resolve().parents[1] / "manual/ux"


def load(name):
    spec = importlib.util.spec_from_file_location(name, UX / f"{name}.py")
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


# kit's albedo module is a kernel-provided tool boundary, not a Python package.
with patch.dict(sys.modules, {"albedo": SimpleNamespace()}):
    lifecycle = load("lifecycle_support")
    seed = load("seed")
    kit = load("kit")


class OwnershipTest(unittest.TestCase):
    def test_unfinished_run_blocks_reseed_after_lock_release(self):
        with tempfile.TemporaryDirectory() as directory:
            lifecycle.reserve_run(Path(directory), "unfinished")
            with (
                patch.object(sys, "argv", ["seed.py", "--base", directory]),
                patch.object(seed, "seed") as build,
            ):
                with self.assertRaises(RuntimeError):
                    seed.main()
                build.assert_not_called()

    def test_seed_cleans_provider_when_daemon_start_and_stop_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            fake = Mock()
            with (
                patch.object(seed, "sh", return_value="daemon"),
                patch.object(seed, "workspace"),
                patch.object(seed, "fake_model", return_value=(fake, "http://fake")),
                patch.object(
                    seed.Daemon, "start", side_effect=RuntimeError("start failed")
                ),
                patch.object(
                    seed.Daemon, "stop", side_effect=RuntimeError("stop failed")
                ),
                patch.object(seed, "CLI", Path(sys.executable)),
            ):
                with self.assertRaises(RuntimeError):
                    seed.seed(Path(directory))
            fake.terminate.assert_called_once()
            fake.wait.assert_called_once()


class ReviewCleanupTest(unittest.IsolatedAsyncioTestCase):
    async def test_existing_run_preserves_evidence_without_starting_tools(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / "seed").mkdir()
            (base / "seed/albedo.sqlite").touch()
            run = base / "runs/review"
            run.mkdir(parents=True)
            shot = run / "evidence.png"
            shot.write_bytes(b"evidence")
            tools = SimpleNamespace(run=Mock())
            with patch.object(kit, "BASE", base), patch.object(kit, "tools", tools):
                with self.assertRaises(FileExistsError):
                    await kit.start("review")
            self.assertEqual(shot.read_bytes(), b"evidence")
            tools.run.assert_not_called()
            with lifecycle.acquire_base(base, exclusive=True):
                pass

    async def test_cleanup_attempts_all_stages_and_retains_marker_on_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            run = lifecycle.reserve_run(base, "review")
            lease = lifecycle.acquire_base(base, exclusive=False)
            browser = SimpleNamespace(
                close=AsyncMock(side_effect=RuntimeError("browser"))
            )
            jobs = [
                SimpleNamespace(
                    stop=AsyncMock(
                        return_value=SimpleNamespace(
                            gone=False, report=lambda: "job survived"
                        )
                    )
                ),
                SimpleNamespace(
                    stop=AsyncMock(return_value=SimpleNamespace(gone=True))
                ),
            ]
            ui = kit.Review("review", run, {}, browser=browser, jobs=jobs, lease=lease)
            cli = SimpleNamespace(text=AsyncMock(side_effect=RuntimeError("cli")))
            with (
                patch.object(kit, "tools", SimpleNamespace(run=Mock(return_value=cli))),
                patch.object(
                    kit, "reap", AsyncMock(return_value=["123 remaining"])
                ) as reap,
            ):
                with self.assertRaises(ExceptionGroup):
                    await ui.stop()
            self.assertEqual(cli.text.await_count, 2)
            for job in jobs:
                job.stop.assert_awaited_once()
            reap.assert_awaited_once_with(ui.home)
            self.assertTrue((run / ".active").exists())
            with self.assertRaises(BlockingIOError):
                lifecycle.acquire_base(base, exclusive=True)
            # A later successful stop can complete the same cleanup.
            browser.close.side_effect = cli.text.side_effect = None
            jobs[0].stop.return_value = SimpleNamespace(gone=True)
            with (
                patch.object(kit, "tools", SimpleNamespace(run=Mock(return_value=cli))),
                patch.object(kit, "reap", AsyncMock(return_value=[])),
            ):
                self.assertEqual(await ui.stop(), [])
            self.assertFalse((run / ".active").exists())
            with lifecycle.acquire_base(base, exclusive=True):
                pass

    async def test_cancellation_waits_for_cleanup(self):
        with tempfile.TemporaryDirectory() as directory:
            run = lifecycle.reserve_run(Path(directory), "review")
            started, finish = asyncio.Event(), asyncio.Event()

            async def close():
                started.set()
                await finish.wait()

            browser = SimpleNamespace(close=close)
            ui = kit.Review("review", run, {}, browser=browser)
            cli = SimpleNamespace(text=AsyncMock())
            with (
                patch.object(kit, "tools", SimpleNamespace(run=Mock(return_value=cli))),
                patch.object(kit, "reap", AsyncMock(return_value=[])) as reap,
            ):
                task = asyncio.create_task(ui.stop())
                await started.wait()
                task.cancel()
                await asyncio.sleep(0)
                self.assertFalse(task.done())
                finish.set()
                with self.assertRaises(asyncio.CancelledError):
                    await task
                reap.assert_awaited_once()
            self.assertFalse((run / ".active").exists())

    async def test_browser_setup_failure_closes_browser_and_jobs(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            home = base / "seed"
            home.mkdir()
            (home / "albedo.sqlite").touch()
            (home / "config.json").write_text(
                json.dumps({"providers": {"ux": {"baseUrl": "http://old"}}})
            )
            (home / "creds.json").write_text("{}")
            fake = SimpleNamespace(
                wait_for=AsyncMock(return_value="http://fake"),
                stop=AsyncMock(return_value=SimpleNamespace(gone=True)),
            )
            web = SimpleNamespace(
                wait_for=AsyncMock(return_value="http://web"),
                stop=AsyncMock(return_value=SimpleNamespace(gone=True)),
            )
            browser = SimpleNamespace(
                new_page=AsyncMock(side_effect=RuntimeError("page failed")),
                close=AsyncMock(),
            )
            cli = SimpleNamespace(text=AsyncMock())

            def run(*argv, **kwargs):
                if argv[0] == "python3":
                    return fake
                if argv[1] == "web" and "--stop" not in argv:
                    return web
                return cli

            tools = SimpleNamespace(
                run=run,
                browser=SimpleNamespace(spawn=AsyncMock(return_value=browser)),
            )
            with (
                patch.object(kit, "BASE", base),
                patch.object(kit, "tools", tools),
                patch.object(kit, "reap", AsyncMock(return_value=[])),
            ):
                with self.assertRaisesRegex(RuntimeError, "page failed"):
                    await kit.start("browser-failure")
            browser.close.assert_awaited_once()
            fake.stop.assert_awaited_once()
            web.stop.assert_awaited_once()
            self.assertFalse((base / "runs/browser-failure/.active").exists())
