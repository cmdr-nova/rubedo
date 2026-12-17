"""Watcher ownership and completion/read races need GC and busy-host control.

Daemon E2E cannot reliably provide that control.
"""

import sys
import textwrap
from pathlib import Path
from types import TracebackType
from typing import Any, Self

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from job_owner_support import Owner


class Kernel:
    """A kernel with the run and files plugins, imported for its cells."""

    def __init__(self) -> None:
        self.owner = Owner(["run", "files"])
        self.cells = 0

    def __enter__(self) -> Self:
        try:
            self.owner.wait_for(lambda frame: frame.get("type") == "ready")
            self.cell(
                "import albedo_cells as kernel, asyncio, gc, weakref\n"
                "from albedo_plugins import run as runner, files as file_plugin"
            )
        except BaseException:
            self.owner.close()
            raise
        return self

    def __exit__(
        self,
        _type: type[BaseException] | None,
        _error: BaseException | None,
        _traceback: TracebackType | None,
    ) -> None:
        self.owner.close()

    def cell(self, code: str) -> dict[str, Any]:
        self.cells += 1
        cell_id = f"c{self.cells}"
        self.owner.send(
            {"type": "execute", "id": cell_id, "code": textwrap.dedent(code)}
        )
        done = self.owner.wait_for(
            lambda frame: frame.get("type") == "done" and frame.get("id") == cell_id
        )
        assert done["status"] == "ok", done
        return done


def test_an_early_read_does_not_consume_the_completion_watcher() -> None:
    with Kernel() as kernel:
        kernel.cell("""
            job = run('echo', 'result')
            output.read(job.id)
            await asyncio.shield(job.task)
            assert not job._read and not job._awaited
            assert output.read(job.id).strip() == 'result'
            assert job._read
        """)


def test_forgotten_jobs_and_internal_file_commands_release_watchers() -> None:
    with Kernel() as kernel:
        kernel.cell("""
            job = run('true')
            await job
            reference = weakref.ref(job)
            runner.forget(job)
            del job
            await file_plugin._run('printf internal')
            await asyncio.sleep(0)
            gc.collect()
            assert reference() is None
            assert not jobs and not kernel.READ_WATCHERS
            assert not [c for c in kernel.ARCHIVES.values() if c.kind == 'job']
        """)


def test_eviction_releases_jobs_but_preserves_held_handles() -> None:
    with Kernel() as kernel:
        kernel.cell("""
            # Exercise eviction, not 64 process launches under the owner's wait.
            runner.RETAINED_LIMIT = kernel.LIMITS['job'] = 4
            held = run('echo', 'held output')
            await held
            disposable = run('true')
            await disposable
            reference = weakref.ref(disposable)
            capture = disposable.capture
            del disposable
            for index in range(runner.RETAINED_LIMIT):
                # Keep this output past job eviction to catch strong watcher ownership.
                kernel.remember(capture)
                await run('true')
            await asyncio.sleep(0)
            gc.collect()
            assert reference() is None and capture.id in kernel.ARCHIVES
            assert capture.id not in kernel.READ_WATCHERS
            assert held.id not in jobs and held.id not in kernel.ARCHIVES
            assert held.id not in kernel.READ_WATCHERS
            assert held.tail().strip() == 'held output' and await held is held
        """)


def test_other_callables_and_replacement_watchers_remain_usable() -> None:
    with Kernel() as kernel:
        kernel.cell("""
            capture = kernel.background_capture('callables')
            reads = []
            kernel.watch_output(capture.id, lambda: reads.append('function'))
            gc.collect()
            output.read(capture.id)
            class Callback:
                def __call__(self):
                    reads.append('callable')
            callback = Callback()
            kernel.watch_output(capture.id, callback)
            output.read(capture.id)
            kernel.watch_output(capture.id, callback.__call__)
            kernel.watch_output(capture.id, lambda: reads.append('replacement'))
            del callback
            gc.collect()
            output.read(capture.id)
            assert reads == ['function', 'callable', 'replacement']
            kernel.forget_output(capture.id)
            assert capture.id not in kernel.READ_WATCHERS
        """)
