"""A pending cell-completion wake must survive the idle swap of a stale kernel.

The incident behind this suite: a session ran a long background cell on a
kernel left stale by a daemon restart. At the turn's end a park nobody kept
asked for a kernel, so the runtime started the swap; the arriving replacement
was dropped with no notice, the old kernel (still holding the cell's pending
completion wake) was stopped, and the model was never told anything. The wake
must instead be admitted before the swap, ride it, and carry the upgrade
notice.

This is also the one scenario for a daemon restarted onto a new python bundle:
the stale kernel is swapped for a current one with its variables restored.
When a stale kernel is swapped and what holds it are checked in
apps/albedo/test/albedo/kernel/kernel_policy_test.gleam, and what a snapshot
keeps in test/harness/kernel/kernel_snapshot_test.py.
"""

import json
import os
import re
from pathlib import Path
from typing import Any

import harness
from harness import Albedo, Provider, Reply, latest_user, python, text
from scenario_support.kernel_support import MARKER, ModelCells, editable_daemon


class SwapWake(ModelCells):
    """A session on an editable python bundle, with cells run through the
    model and a background deadline short enough to background a held job."""

    bundle: Path

    def script(self, request: dict[str, Any]) -> Reply:
        user = latest_user(request)
        if "background python cells finished" in user:
            return text("wake seen")
        if user.startswith("hold"):
            return text("holding", delay=4.0)
        if request["input"][-1].get("role") == "user" and self.cells:
            return python(self.cells.pop(0))
        return text("ok")

    def prepare(self, app: Albedo) -> None:
        launcher, self.bundle = editable_daemon(app.root)
        app.env["ALBEDO_DAEMON"] = str(launcher)
        app.env["ALBEDO_CELL_BACKGROUND_SECONDS"] = "0.5"

    def kernel(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            return json.load(response)["kernel"]

    def held_cell(self) -> tuple[Path, str]:
        """Cell code whose backgrounded job runs until the gate is released:
        the cell finishes only when the test decides, like the incident's
        build, and the kernel's loop stays free to answer the daemon."""
        gate = self.app.workspace / "cell-gate"
        os.mkfifo(gate)
        program = f"open({str(gate)!r}, 'rb').read(1)"
        code = (
            "import os, sys\nsurvivor = 41\n"
            f"j = run(sys.executable, '-c', {program!r})\n"
            "await j\n('gate done',)"
        )
        return gate, code

    def wait_for_wake(self) -> str:
        def wake_message() -> str | None:
            for record in reversed(self.provider.requests):
                user = latest_user(record["request"])
                if "background python cells finished" in user:
                    return user
            return None

        return harness.wait_until(
            wake_message, 40, "the cell completion wake never reached the model"
        )


def test_a_pending_cell_wake_survives_the_idle_kernel_swap() -> None:
    swap = SwapWake()
    with (
        Provider(swap.script) as swap.provider,
        Albedo(swap.provider, protocol="responses", prepare=swap.prepare) as swap.app,
    ):
        swap.session = swap.app.session()
        gate, code = swap.held_cell()
        try:
            check_the_swap(swap, gate, code)
        finally:
            harness.release_fifo(gate)


def check_the_swap(swap: SwapWake, gate: Path, code: str) -> None:
    app, provider, session = swap.app, swap.provider, swap.session
    first, _ = swap.cell(code)
    assert first["status"] == "backgrounded", first

    with (swap.bundle / "runtime/process/albedo_bundle.py").open("a") as source:
        source.write(MARKER)
    app.restart()

    # One slow turn on the still-stale kernel (its live job holds the
    # swap). The gate is released mid-turn, so the background cell
    # finishes and its wake retries while the session is busy, exactly as
    # in the incident; the spurious park used to fire when this turn
    # ended, starting a swap that killed the wake with the old kernel.
    app.prompt(session, "hold").close()
    harness.wait_until(
        lambda: any(
            harness.latest_user(r["request"]).startswith("hold")
            for r in provider.requests
        ),
        30,
        "hold turn never started",
    )
    harness.wait_until(
        lambda: harness.release_fifo(gate), 10, "the held job never opened its gate"
    )
    app.idle(session)

    swap.wait_for_wake()
    app.idle(session)

    # The wake was admitted before the swap and survived it; the upgrade
    # notice reaches the model with the next cell, which runs on the
    # swapped kernel.
    swapped, prompt = swap.cell(
        "import albedo_bundle, os\n"
        "(survivor, getattr(albedo_bundle, 'MARKER', None), os.getpid())"
    )
    assert "The python kernel was upgraded to the new python bundle" in prompt
    assert re.search(r"Restored: [^.]*\bsurvivor\b", prompt), prompt
    assert swapped.get("status") == "ok", swapped
    survivor, marker, _pid = swapped["value"].strip("()").split(", ")
    assert (survivor, marker) == ("41", "'new bundle'"), swapped
    assert not swap.kernel()["stale"]
