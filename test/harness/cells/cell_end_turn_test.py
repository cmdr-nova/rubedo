"""Verify quiet-turn guards and host-route fallback without a daemon.

E2E always pairs the kernel with the current daemon, which accepts
`cells.end_turn`; driving the kernel directly tests the fallback to
`cells.no_reply` when an older daemon refuses `cells.end_turn` as unknown,
and confirms real refusals like "no turn is running" do not fall back.
"""

import contextlib
from collections.abc import Callable, Generator
from typing import Any

from kernel_owner_support import OwnerChannel
from media_capture_support import IMAGE, PNG

REFUSAL = "end_turn cannot run when the cell has stdout/stderr output or attached media"


@contextlib.contextmanager
def ready_channel() -> Generator[OwnerChannel]:
    channel = OwnerChannel([])
    try:
        assert channel.recv()["type"] == "ready"
        yield channel
    finally:
        channel.close()


def run_and_serve(
    channel: OwnerChannel,
    id: str,
    code: str,
    handler: Callable[[str], dict[str, Any]] | None = None,
) -> tuple[dict[str, Any], list[str]]:
    channel.send({"type": "execute", "id": id, "code": code})
    calls = []
    while True:
        frame = channel.wait_for(
            lambda f: f["type"] == "call" or (f["type"] == "done" and f["id"] == id)
        )
        if frame["type"] == "done":
            return frame, calls
        method = frame["method"]
        calls.append(method)
        reply = {"ok": True, "value": None} if handler is None else handler(method)
        channel.send({"type": "reply", "id": frame["id"], "value": reply})


def test_falls_back_to_cells_no_reply_when_daemon_rejects_end_turn() -> None:
    def old_daemon(method: str) -> dict[str, Any]:
        if method == "cells.end_turn":
            return {
                "ok": False,
                "code": "cell",
                "message": "unknown cells operation",
            }
        if method == "cells.no_reply":
            return {"ok": True, "value": None}
        raise AssertionError(f"unexpected call {method!r}")

    with ready_channel() as channel:
        for index, code in enumerate(
            (
                "await end_turn('done')",
                "await no_reply('alias')",
            )
        ):
            done, calls = run_and_serve(channel, f"fallback-{index}", code, old_daemon)
            assert done["status"] == "ok", (code, done)
            assert calls == ["cells.end_turn", "cells.no_reply"], code


def test_idle_refusal_does_not_retry_legacy_route() -> None:
    def idle_daemon(method: str) -> dict[str, Any]:
        assert method == "cells.end_turn"
        return {"ok": False, "code": "cell", "message": "no turn is running"}

    with ready_channel() as channel:
        done, calls = run_and_serve(channel, "idle", "await end_turn()", idle_daemon)
    assert done["status"] == "error", done
    assert "no turn is running" in done["output"]
    assert calls == ["cells.end_turn"]


def test_silent_cells_can_quiet_the_turn() -> None:
    with ready_channel() as channel:
        for name in ("end_turn", "no_reply"):
            result, calls = run_and_serve(
                channel, f"silent-{name}", f"print('', end='')\nawait {name}()"
            )
            assert result["status"] == "ok", (name, result)
            assert result["output"] == "", name
            assert calls == ["cells.end_turn"], name


def test_refusal_returns_output_and_media() -> None:
    cases = (
        ("print('printed output')", "printed output\n", []),
        ("import sys; sys.stderr.write('stderr output')", "stderr output", []),
        ("import os; os.write(1, b'fd 1 output')", "fd 1 output", []),
        ("import os; os.write(2, b'fd 2 output')", "fd 2 output", []),
        ("import os; os.write(2, b'\\xe2')", "�", []),
        (IMAGE, "", [PNG]),
    )
    with ready_channel() as channel:
        for name in ("end_turn", "no_reply"):
            for index, (source, output, images) in enumerate(cases):
                case = (name, source)
                result, calls = run_and_serve(
                    channel, f"{name}-{index}", f"{source}\nawait {name}()"
                )
                assert result["status"] == "error", (case, result)
                assert REFUSAL in result["output"], case
                assert result["output"].startswith(output), (case, result)
                assert result["images"] == images, case
                assert calls == [], case


def test_force_quiets_the_turn_with_output_and_media() -> None:
    with ready_channel() as channel:
        for name in ("end_turn", "no_reply"):
            done, calls = run_and_serve(
                channel,
                f"forced-{name}",
                IMAGE + f"print('kept output')\nawait {name}(force=True)",
            )
            assert done["status"] == "ok", (name, done)
            assert done["output"] == "kept output\n", name
            assert done["images"] == [PNG], name
            assert calls == ["cells.end_turn"], name
