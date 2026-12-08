"""A session's kernel outlives its daemon and its connection.

The kernel runs detached and the daemon connects to its socket directly; it
reattaches after a restart (graceful or crash) and after the connection drops
mid-cell, so the namespace, the kernel process, and an in-flight cell's result
all survive. Stopping the daemon with its kernels ends them instead.

The reattach, wedge and orphan verdicts are checked on a test clock in
apps/albedo/test/albedo/kernel/kernel_policy_test.gleam and
driver_model_test.gleam.
"""

import ast
import json
import os
import signal
import subprocess
from contextlib import suppress
from pathlib import Path
from typing import Any

import pytest

import harness
from harness import Albedo, Provider, Reply, alive, python, text


def bridges(home: Path) -> list[int]:
    """Pids of the bridges whose kernel lives under this daemon's home."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="],  # noqa: S607
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if "albedo_bridge.py" in line and str(home) in line
    ]


def kill(*pids: int) -> None:
    for pid in pids:
        with suppress(OSError):
            os.kill(pid, signal.SIGKILL)


class Kernel:
    """One session's kernel, fed one cell per model turn."""

    def __init__(self) -> None:
        self.cells: list[str] = []
        self.cell_timeout_ms = 60_000

    def __call__(self, request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user" and self.cells:
            return python(self.cells.pop(0), timeout_ms=self.cell_timeout_ms)
        return text("ok")

    def bind(self, app: Albedo, provider: Provider) -> None:
        self.app, self.provider = app, provider
        self.session = app.session()

    def cell(self, code: str) -> dict[str, Any]:
        """Run one cell through a model turn and return its tool result."""
        self.cells.append(code)
        self.app.prompt(self.session, "run it").close()
        self.app.idle(self.session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        return results[-1]

    def last_prompt(self) -> str:
        """The newest model request's user text: where a notice would ride."""
        request = next(
            record["request"]
            for record in reversed(self.provider.requests)
            if any(
                item.get("role") == "user"
                for item in record["request"].get("input", [])
            )
        )
        return [
            item["content"] for item in request["input"] if item.get("role") == "user"
        ][-1]


def test_a_kernel_carries_on_across_restarts_drops_and_sigterm() -> None:
    """One kernel, its namespace and its job through every way the daemon
    lets go of it: graceful and crash restarts, a connection dropped
    mid-cell, and SIGTERM. Each restart's first request says what carried
    on, once."""
    kernel = Kernel()
    with (
        Provider(kernel) as provider,
        Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="5", ALBEDO_IDLE_SECONDS="600"
            ),
        ) as app,
    ):
        kernel.bind(app, provider)
        carries_on(kernel)


def carries_on(model: Kernel) -> None:
    first = model.cell("import os\nsurvivor = 41\nos.getpid()")
    kernel = first["value"]
    model.app.restart()
    model.cells.append("survivor")
    model.app.prompt(model.session, "run it").close()
    model.app.idle(model.session)
    assert (
        "The python kernel reattached; its variables and jobs carried on."
        " Nothing was running."
    ) in model.last_prompt()

    # A live job keeps the kernel between turns and rides the notice.
    started = model.cell(
        "import asyncio\nhold = run('sleep', '120')\nawait asyncio.sleep(0.3)\nhold.id"
    )
    job = started["value"].strip("'\"")
    model.app.restart()
    after_stop = model.cell("survivor += 1\n(survivor, os.getpid())")
    assert after_stop["value"] == f"(42, {kernel})"
    prompt = model.last_prompt()
    assert "<system-notice>The python kernel reattached" in prompt
    assert ("Jobs still running: " + job) in prompt
    assert "sleep 120" in prompt
    model.cell("pass")
    assert "The python kernel reattached" not in model.last_prompt()

    model.app.restart(crash=True)
    after_crash = model.cell("survivor += 1\n(survivor, os.getpid())")
    assert after_crash["value"] == f"(43, {kernel})"

    # The kernel drops the daemon's connection from its side a second in;
    # the cell's result still arrives, over no bridge.
    assert bridges(model.app.home) == [], "a local kernel kept a bridge"
    slept = model.cell(
        "import socket, sys, threading\n"
        "link = sys.modules['albedo_cells'].STATE.link\n"
        "threading.Timer(1, link.connection.shutdown, [socket.SHUT_RDWR]).start()\n"
        "threading.Event().wait(3)\nprint('woke')\nos.getpid()"
    )
    assert slept["status"] == "ok", slept
    assert slept["output"].strip() == "woke"
    assert slept["value"] == kernel
    assert bridges(model.app.home) == []

    # SIGTERM closes the session's shell command and keeps its kernel:
    # kernel jobs survive detach, a person's shell command does not.
    marker = model.app.workspace / "sigterm-shell-pid"
    command_id = harness.operation_id()
    with model.app.api(
        f"/sessions/{model.session}/shell-commands/{command_id}",
        {"command": "echo $$ > sigterm-shell-pid; exec sleep 120"},
        method="PUT",
    ) as response:
        json.load(response)
    harness.wait_until(
        lambda: marker.exists() and marker.read_text().strip(),
        10,
        "the shell command did not start",
    )
    shell_pid = int(marker.read_text())
    try:
        log = model.app.home / "daemon.log"
        offset = log.stat().st_size
        pid = model.app.connection["pid"]
        os.kill(pid, signal.SIGTERM)
        # The first signal may already have ended the VM.
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGTERM)
        # The backstop forces a halt after 15 s, with room for scheduling.
        if not model.app.daemon._gone(timeout=20):
            pytest.fail("the daemon outlived SIGTERM")
        tail = log.read_text(errors="replace")[offset:]
        drains = [line for line in tail.splitlines() if line.startswith("shutdown: ")]
        assert len(drains) == 1, tail
        assert "SIGTERM received - shutting down" not in tail
        # The shell helper finishes group cleanup after its daemon port closes.
        harness.wait_until(
            lambda: not alive(shell_pid), 10, "the session shell outlived the drain"
        )
        # The daemon is gone already, so restarting only boots the next one.
        model.app.restart()
        after = model.cell("survivor += 1\n(survivor, os.getpid())")
        assert after["value"] == f"(44, {kernel})"
        notes = [
            part["text"]
            for entry in model.app.history(model.session)["items"]
            if entry["kind"] == "note"
            for part in entry["content"]
            if part["kind"] == "text"
        ]
        assert not [note for note in notes if "variables are gone" in note]

        # `daemon --stop --kernels` ends the kernel instead of leaving it; the
        # next daemon starts a fresh one with the variables the session saved.
        model.app.cli("daemon", "--stop", "--kernels")
        harness.wait_until(
            lambda: not alive(int(kernel)),
            15,
            "the kernel outlived daemon --stop --kernels",
        )
        model.app.restart()
        fresh = model.cell("survivor += 1\n(survivor, os.getpid())")
        survivor, pid = ast.literal_eval(fresh["value"])
        assert survivor == 45
        assert str(pid) != kernel
    finally:
        kill(shell_pid)
