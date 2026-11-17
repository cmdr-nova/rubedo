from __future__ import annotations

import os
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
for extra in (ROOT / "test", ROOT / "test/manual/ux"):
    if str(extra) not in sys.path:
        sys.path.insert(0, str(extra))

from manual.ux import perf, seed  # noqa: E402


class WorktreeDiscoveryTest(unittest.TestCase):
    def test_origin_root_follows_jj_and_git_worktree_pointers(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = Path(raw)
            main_repo = base / "main"
            (main_repo / "cli/bin").mkdir(parents=True)
            (main_repo / ".jj/repo").mkdir(parents=True)
            cli_bin = main_repo / "cli/bin/albedo"
            cli_bin.write_text("#!/bin/sh\nexit 0\n")
            cli_bin.chmod(0o755)

            jj_wt = base / "wt/jj-child"
            (jj_wt / ".jj").mkdir(parents=True)
            (jj_wt / ".jj/repo").write_text(
                os.path.relpath(main_repo / ".jj/repo", jj_wt / ".jj")
            )
            self.assertEqual(seed.origin_root(jj_wt), main_repo.resolve())

            git_wt = base / "wt/git-child"
            git_wt.mkdir(parents=True)
            git_dir = main_repo / ".git/worktrees/git-child"
            git_dir.mkdir(parents=True)
            (git_wt / ".git").write_text(f"gitdir: {git_dir}\n")
            self.assertEqual(seed.origin_root(git_wt), main_repo.resolve())

    def test_find_cli_prefers_explicit_and_base_bin(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = Path(raw)
            (base / "bin").mkdir()
            pinned = base / "bin/albedo"
            pinned.write_text("#!/bin/sh\nexit 0\n")
            pinned.chmod(0o755)
            self.assertEqual(seed.find_cli(base, explicit=pinned), pinned.resolve())


class PerfHelpersTest(unittest.IsolatedAsyncioTestCase):
    async def test_interleave_rotates_order_and_summarizes_medians(self) -> None:
        order: list[tuple[int, str]] = []

        async def control(rep: int) -> dict[str, float | int]:
            order.append((rep, "ctl"))
            return {"nodes": 1000 + rep, "raf_per_s": 0.0}

        async def variant(rep: int) -> dict[str, float | int]:
            order.append((rep, "var"))
            return {"nodes": 500 + rep * 2, "raf_per_s": 0.5 * rep}

        rows, summary = await perf.interleave(
            {"ctl": control, "var": variant}, reps=3, rotate=True
        )
        self.assertEqual(
            order,
            [
                (0, "ctl"),
                (0, "var"),
                (1, "var"),
                (1, "ctl"),
                (2, "ctl"),
                (2, "var"),
            ],
        )
        self.assertEqual(len(rows), 6)
        self.assertEqual(summary["ctl"]["nodes"]["text"], "1001 [1000-1002]")
        self.assertEqual(summary["var"]["nodes"]["text"], "502 [500-504]")
        self.assertEqual(summary["var"]["raf_per_s"]["text"], "0.50 [0.00-1.00]")

    def test_summarize_trace_events_extracts_rates_and_main_cpu(self) -> None:
        events = [
            {
                "ph": "M",
                "pid": 10,
                "tid": 1,
                "name": "process_name",
                "args": {"name": "Renderer"},
            },
            {
                "ph": "M",
                "pid": 10,
                "tid": 1,
                "name": "thread_name",
                "args": {"name": "CrRendererMain"},
            },
            {
                "ph": "M",
                "pid": 20,
                "tid": 2,
                "name": "process_name",
                "args": {"name": "GPU Process"},
            },
            {
                "ph": "M",
                "pid": 20,
                "tid": 2,
                "name": "thread_name",
                "args": {"name": "VizCompositorThread"},
            },
            {
                "ph": "X",
                "pid": 10,
                "tid": 1,
                "name": "ThreadControllerImpl::RunTask",
                "dur": 10_000,
                "tdur": 8_000,
            },
            {
                "ph": "X",
                "pid": 10,
                "tid": 1,
                "name": "FireAnimationFrame",
                "dur": 1000,
                "tdur": 1000,
            },
            {
                "ph": "X",
                "pid": 10,
                "tid": 1,
                "name": "FireAnimationFrame",
                "dur": 1000,
                "tdur": 1000,
            },
            {
                "ph": "X",
                "pid": 10,
                "tid": 1,
                "name": "ProxyMain::BeginMainFrame",
                "dur": 2000,
                "tdur": 2000,
            },
            {
                "ph": "X",
                "pid": 20,
                "tid": 2,
                "name": "Display::DrawAndSwap",
                "dur": 500,
                "tdur": 500,
            },
        ]
        summary = perf.summarize_trace_events(events, elapsed=2.0)
        self.assertEqual(summary["main_ms_s"], 4.0)
        self.assertEqual(summary["raf_per_s"], 1.0)
        self.assertEqual(summary["frames_per_s"], 0.5)
        self.assertEqual(summary["draws_per_s"], 0.5)

    def test_evaluate_budgets_names_regressions_and_animations(self) -> None:
        measured = {
            "dense": {
                "raf_per_s": 60.0,
                "nodes": 12000,
                "animations": ["shimmer@div.ghost"],
            },
            "wheel": {"oscillating_frames": 3, "grew_distance": 400},
        }
        budgets = {
            "dense": {"raf_per_s": ("max", 2.0), "nodes": ("max", 9500)},
            "wheel": {"oscillating_frames": ("max", 0), "grew_distance": ("min", 1200)},
        }
        failures = perf.evaluate_budgets(measured, budgets)
        self.assertEqual(
            failures,
            [
                "dense.raf_per_s grew to 60.0 (budget <= 2.0) (running infinite animations: shimmer@div.ghost)",
                "dense.nodes grew to 12000 (budget <= 9500)",
                "wheel.oscillating_frames grew to 3 (budget <= 0)",
                "wheel.grew_distance fell to 400 (budget >= 1200)",
            ],
        )

    async def test_check_builds_temp_dist_by_default_and_cleans_up(self) -> None:
        from unittest import mock
        from manual.ux import kit

        built_paths: list[Path] = []
        started_dists: list[Path] = []

        async def fake_build(target: Path | str | None = None) -> Path:
            assert target is not None
            path = Path(target)
            path.mkdir(parents=True, exist_ok=True)
            (path / "index.html").write_text("<!doctype html>")
            built_paths.append(path)
            return path

        class DummyUI:
            stopped_while_present = False

            async def fresh(self, *_args: object, **_kwargs: object) -> None:
                raise RuntimeError("stop after verifying dist")

            async def stop(self) -> list[str]:
                self.stopped_while_present = built_paths[0].exists()
                return []

        dummy = DummyUI()

        async def fake_start(*_args: object, **kwargs: object) -> DummyUI:
            dist_arg = kwargs["dist"]
            assert isinstance(dist_arg, Path)
            started_dists.append(dist_arg)
            return dummy

        with (
            mock.patch.object(kit, "build", side_effect=fake_build),
            mock.patch.object(perf, "start", side_effect=fake_start),
        ):
            with self.assertRaisesRegex(RuntimeError, "stop after verifying dist"):
                await perf.check(base="/tmp/unused")

        self.assertEqual(len(built_paths), 1)
        self.assertEqual(started_dists, built_paths)
        self.assertTrue(dummy.stopped_while_present)
        self.assertFalse(built_paths[0].exists())
        self.assertFalse(built_paths[0].parent.exists())

        with tempfile.TemporaryDirectory() as missing:
            with self.assertRaises(FileNotFoundError):
                await perf.check(dist=Path(missing) / "no-such-dist")


if __name__ == "__main__":
    unittest.main()
