"""The API a cell reaches for, in a real kernel with no daemon.

Jobs a cell starts (text(), wait_for(), awaiting them), the names a model
expects in scope, refusals that point at the right tool, and the injected
tools a cell must not shadow. A defect here gives a model a wrong answer or
an exception it cannot act on. All of it is the kernel's own; the e2e
versions ran each case through a daemon, a fake provider and a model turn.
"""

from contextlib import closing
from pathlib import Path
from typing import Any, cast

from kernel_owner_support import HostError, Kernel


def execute(kernel: Kernel, code: str) -> str:
    done = kernel.execute(code)
    assert done["status"] == "ok", done
    return done["output"]


def test_process_guard_suggests_only_available_bindings() -> None:
    for modules in ((), ("run",)):
        with closing(Kernel(modules)) as kernel:
            refused = kernel.execute("import subprocess\nsubprocess.run(['pwd'])")
            assert refused["status"] == "error"
            assert "Refused" in refused["output"]
            assert ("await run('pwd')" in refused["output"]) == bool(modules)
            sleep = kernel.execute("time.sleep(2)")
            assert sleep["status"] == "error"
            assert ("run()" in sleep["output"]) == bool(modules)
            broken = kernel.execute("x = '\x00'")
            assert broken["status"] == "error"
            assert "files." not in broken["output"]


def test_text_returns_plain_output_and_raises_with_the_last_lines() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        program = (
            "import sys; print('\\x1b[32mgreen\\x1b[0m'); "
            "print('10%\\r100%'); sys.exit(int(sys.argv[1]))"
        )
        output = execute(
            kernel,
            f"program = {program!r}\n"
            "print(repr(await run(sys.executable, '-c', program, '0').text()))\n"
            "try:\n"
            "    await run(sys.executable, '-c', program, '3').text()\n"
            "except RuntimeError as error:\n"
            "    print(type(error).__name__, repr(str(error).splitlines()[0]))\n"
            "    print(repr(error.output))\n"
            "print(repr(await run(sys.executable, '-c', program, '3')"
            ".text(check=False)))\n"
            # `await` takes the slice with it; the slice applies to the text.
            "print(repr(await run(sys.executable, '-c', program, '0').text()[-5:]))\n"
            "job = run(sys.executable, '-c', program, '3')\n"
            "print(repr(await parallel(job.text(check=False)[:5])))",
        )
        lines = output.splitlines()
        assert lines[0] == repr("green\n100%\n")
        assert lines[1].split()[0] == "JobFailed"
        assert "exited 3" in lines[1]
        assert lines[2] == repr("green\n100%\n")
        assert lines[3] == repr("green\n100%\n")
        assert lines[4] == repr("100%\n")
        assert lines[5] == repr(["green"])


def test_wait_for_returns_the_line_and_leaves_the_job_running() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        server = (
            "import sys, time; print('starting', flush=True); time.sleep(0.4); "
            "print('ready on 4321', flush=True); time.sleep(60)"
        )
        output = execute(
            kernel,
            "import re\n"
            f"server = run(sys.executable, '-c', {server!r})\n"
            "print(repr(await server.wait_for('ready', timeout=20)))\n"
            "print(repr(await server.wait_for(re.compile(r'on \\d+'), timeout=1)))\n"
            "print(server.exit_code)\n"
            "try:\n"
            "    await server.wait_for('never', timeout=0.5)\n"
            "except TimeoutError as error:\n"
            "    print('timeout', 'still running' in str(error))\n"
            "await server.stop()\n"
            "quick = run(sys.executable, '-c', 'print(1)')\n"
            "try:\n"
            "    await quick.wait_for('ready', timeout=20)\n"
            "except RuntimeError as error:\n"
            "    print(type(error).__name__, 'without printing' in str(error))",
        )
        assert output.splitlines() == [
            repr("ready on 4321"),
            repr("ready on 4321"),
            "None",
            "timeout True",
            "JobFailed True",
        ]


def test_cells_get_the_api_a_model_reaches_for() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        output = execute(
            kernel,
            "job = run('echo', 'hello')\n"
            "await job\n"
            "assert (await job.tail()).strip() == 'hello'\n"
            "assert (await job.head(lines=1)).strip() == 'hello'\n"
            "assert output.read(job.id, 0, 3) == 'hel'\n"
            "try:\n"
            "    output.read(job.id, limit=10**7)\n"
            "except ValueError as error:\n"
            "    assert 'offset=' in str(error), error\n"
            "else:\n"
            "    raise AssertionError('over-cap limit shortened silently')\n"
            "from albedo import files as imported\n"
            "assert imported is files\n"
            "assert re.fullmatch('a+', 'aa') and Path('.').is_dir()\n"
            "assert hashlib.md5(b'').hexdigest() and json.dumps(os.sep)\n"
            "try:\n"
            "    run('true', timeout=120000)\n"
            "except ValueError as error:\n"
            "    assert 'seconds' in str(error) and "
            "'milliseconds' in str(error), error\n"
            "try:\n"
            "    time.sleep(2)\n"
            "except PermissionError as error:\n"
            "    assert 'run()' in str(error) and "
            "'asyncio.sleep' in str(error), error\n"
            "time.sleep(0.01)\n"
            "await asyncio.sleep(0.01)\n"
            "print('api shapes ok')",
        )
        assert output.strip() == "api shapes ok"


def test_parallel_awaits_handles_that_do_not_hash() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        # A remote reference compares by value and is unhashable, so
        # asyncio.gather's own dict of arguments refused it outright.
        output = execute(
            kernel,
            "class Ref:\n"
            "    __hash__ = None\n"
            "    def __init__(self, value):\n"
            "        self.value = value\n"
            "    async def _wait(self):\n"
            "        return self.value\n"
            "    def __await__(self):\n"
            "        return self._wait().__await__()\n"
            "print(await parallel(Ref(1), [Ref(2), Ref(3)]))",
        )
        assert output.strip() == "[1, 2, 3]"


def test_chdir_moves_run_and_files() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        workspace = Path(kernel.workspace)
        (workspace / "sub").mkdir()
        (workspace / "sub" / "note.txt").write_text("inside\n")
        output = execute(
            kernel,
            "os.chdir('sub')\n"
            "print(await run(sys.executable, '-c', "
            "'import os; print(os.getcwd())').text())\n"
            "print(files.read('note.txt'))",
        )
        assert str((workspace / "sub").resolve()) in output
        assert "inside" in output


def test_tool_shadowing_is_refused_and_locals_and_stdlib_recover() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        (Path(kernel.workspace) / "note.txt").write_text("recovered\n")
        for bad in (
            "ran_before = True\nfiles = 1",
            "del files",
            "end_turn = 1",
            "del end_turn",
            "no_reply = 1",
            "del no_reply",
            "def overwrite():\n    global output\n    output = 1",
        ):
            failed = kernel.execute(bad)
            assert failed["status"] == "error", failed
            assert "kernel tool" in failed["output"]
        output = execute(
            kernel,
            "assert 'ran_before' not in globals()\n"
            "try:\n"
            "    globals()['files'] = 1\n"
            "except PermissionError as err:\n"
            "    assert 'kernel tool' in str(err)\n"
            "else:\n"
            "    raise AssertionError('runtime globals() overwrite was not refused')\n"
            "from albedo import end_turn, files, no_reply\n"
            "def local_scope(files):\n"
            "    return [output for output in (files,)]\n"
            "assert local_scope('ok') == ['ok']\n"
            "json = 'shadowed'\n"
            "assert json == 'shadowed'\n"
            "del json\n"
            "assert json.dumps(1) == '1'\n"
            "import builtins\nassert not hasattr(builtins, 'files')\n"
            "print(files.read('note.txt'))",
        )
        assert "recovered" in output


def test_a_cell_reports_how_long_it_ran() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        slept = kernel.execute("import asyncio\nawait asyncio.sleep(0.3)")
        assert slept["duration"] >= 0.3
        assert slept["duration"] < 5


# Cancelling cells, including a backgrounded one and the cell itself.


def background_kernel() -> closing[Kernel]:
    # The daemon answers cells.list from its journal: here, the cell that
    # asks is the one started cell.
    kernel = Kernel(
        env={"ALBEDO_CELL_BACKGROUND_SECONDS": "0.5"},
        host=lambda method, args: (
            [{"id": f"s/c{kernel.cells}", "status": "started"}]
            if method == "cells.list"
            else None
        ),
    )
    return closing(kernel)


def test_a_cell_that_cancels_itself_leaves_the_kernel_running() -> None:
    with background_kernel() as kernel:
        cancelled = kernel.execute(
            "own = next(c['id'] for c in await cells.list() "
            "if c['status'] == 'started')\n"
            "print(await cells.cancel(own))"
        )
        assert cancelled["status"] == "interrupted", cancelled
        alive = kernel.execute("print('alive')")
        assert alive["output"].strip() == "alive"


def test_a_cancel_names_the_jobs_the_cell_leaves_running() -> None:
    with background_kernel() as kernel:
        started = kernel.execute(
            "held = run('sleep', '30')\nimport asyncio\nawait asyncio.Event().wait()"
        )
        assert started["status"] == "backgrounded", started
        output = kernel.execute(f"print(await cells.cancel({started['id']!r}))")[
            "output"
        ]
        assert "started jobs that the cancel leaves running" in output
        assert "(sleep 30)" in output
        assert output.strip().splitlines()[-1] == "True"


def test_a_backgrounded_cell_is_interrupted_at_its_original_deadline() -> None:
    with background_kernel() as kernel:
        # Backgrounding returns the turn early but keeps the cell's own
        # deadline, whether the cell awaits or blocks the kernel's loop.
        cells = {
            "awaits": "import asyncio\nawait asyncio.Event().wait()",
            "blocks": "import threading\nthreading.Event().wait(30)",
        }
        for kind, code in cells.items():
            cell = f"s/{kind}"
            kernel.send(
                {"type": "execute", "id": cell, "code": code, "timeout_ms": 1800}
            )
            outcomes = [
                kernel.wait_for(
                    lambda f, cell=cell: f["type"] == "done" and f["id"] == cell
                )["status"]
                for _ in range(2)
            ]
            assert outcomes == ["backgrounded", "interrupted"]
            wake = kernel.wait_for(
                lambda f: f["type"] == "call" and f["method"] == "cells.completed"
            )
            kernel.answer(wake)
            assert f"{cell}: status=interrupted" in wake["args"]["text"]


def test_stopping_a_backgrounded_cell_promotes_the_job_it_leaves() -> None:
    with background_kernel() as kernel:
        # The owner stops a backgrounded cell as a job (the jobs view's stop):
        # the cell is interrupted, and the job it started keeps running as
        # a job of its own rather than a child of a cell that is gone.
        started = kernel.execute(
            "# wait with child job\n"
            "held = run('sleep', '30')\nimport asyncio\nawait asyncio.Event().wait()"
        )
        assert started["status"] == "backgrounded", started
        cell = started["id"]
        kernel.send({"type": "job_stop", "id": cell})
        stopped = kernel.wait_for(lambda f: f["type"] == "job_stop" and f["id"] == cell)
        assert stopped["ok"], stopped
        ended = kernel.wait_for(lambda f: f["type"] == "done" and f["id"] == cell)
        assert ended["status"] == "interrupted", ended
        kernel.send({"type": "job_list", "id": "list"})
        listing = kernel.wait_for(
            lambda f: f["type"] == "job_list" and f["id"] == "list"
        )
        running = [job for job in listing["jobs"] if job["state"] == "running"]
        assert [(job["kind"], job["command"], job["parent_id"]) for job in running] == [
            ("command", "sleep 30", None)
        ], listing


def test_a_result_the_journal_refuses_is_announced_as_not_journaled() -> None:
    # A durable cell's result goes to the journal (cells.finish) before
    # its wake. When the journal refuses it, the wake says so, and the
    # cell's output keeps the result and why it is unconfirmed.
    calls: list[tuple[str, object]] = []

    def host(method: str, args: object) -> None:
        calls.append((method, args))
        if method == "cells.finish":
            raise HostError("failed", "journal write refused")
        return

    with closing(
        Kernel(env={"ALBEDO_CELL_BACKGROUND_SECONDS": "0.5"}, host=host)
    ) as kernel:
        started = kernel.execute(
            "import asyncio\ngate = asyncio.Event()\nawait gate.wait()\n"
            "print('after detach')\n{'answer': 42}",
            durable=True,
        )
        assert started["status"] == "backgrounded", started
        cell = started["id"]
        kernel.execute("gate.set()")
        while not any(method == "cells.completed" for method, _ in calls):
            kernel.answer(kernel.wait_for(lambda f: f["type"] == "call"))
        [wake] = [args for method, args in calls if method == "cells.completed"]
        assert (
            f"{cell}: status=ok, result not journaled"
            in cast("dict[str, Any]", wake)["text"]
        )
        shown = kernel.execute(f"print(output.read({cell!r}))")["output"]
        assert "could not be journaled: journal write refused" in shown
        assert "{'answer': 42}" in shown
        assert shown.count("after detach") == 1, shown
