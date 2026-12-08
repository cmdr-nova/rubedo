"""Retained cell results keep persistence faults beyond the output preview.

A real kernel owner can refuse settlement deterministically and replay the
execute ID, a transport race the daemon E2E harness cannot reliably induce.
"""

from kernel_owner_support import OwnerChannel


def test_long_output_replay_keeps_the_persistence_warning() -> None:
    check_replay(False)


def test_warning_capture_failure_still_retires_and_keeps_warning() -> None:
    check_replay(True)


def check_replay(break_capture: bool) -> None:
    channel = OwnerChannel([])
    try:
        replay_on(channel, break_capture)
    finally:
        channel.close()


def replay_on(channel: OwnerChannel, break_capture: bool) -> None:
    assert channel.recv()["type"] == "ready"
    setup = "import albedo_cells as kernel\nkernel.BACKGROUND_SECONDS = 0.01"
    if break_capture:
        setup += (
            "\noriginal_write = kernel.Capture.write\n"
            "def fail_warning(self, text):\n"
            '    if text.startswith("\\n[cell result could not be journaled:"):\n'
            '        raise MemoryError("warning capture failed")\n'
            "    return original_write(self, text)\n"
            "kernel.Capture.write = fail_warning\n"
        )
    channel.send(
        {
            "type": "execute",
            "id": "setup",
            "code": setup,
        }
    )
    channel.wait_for(lambda f: f["type"] == "done" and f["id"] == "setup")
    message = {
        "type": "execute",
        "id": "long",
        "durable": True,
        "code": "await kernel.host('test.gate', {})\nprint('x' * 40000)\n42",
    }
    channel.send(message)
    started = channel.wait_for(
        lambda f: f["type"] == "call" and f.get("method") == "cells.started"
    )
    channel.send(
        {"type": "reply", "id": started["id"], "value": {"ok": True, "value": None}}
    )
    gate = channel.wait_for(
        lambda f: f["type"] == "call" and f.get("method") == "test.gate"
    )
    channel.send({"type": "cell_claim", "id": "claim", "cell": "long"})
    claim = channel.wait_for(lambda f: f["type"] == "cell_claim" and f["id"] == "claim")
    assert claim["done"]["status"] == "backgrounded"
    channel.send(
        {"type": "reply", "id": gate["id"], "value": {"ok": True, "value": None}}
    )
    call = channel.wait_for(
        lambda f: f["type"] == "call" and f.get("method") == "cells.finish"
    )
    channel.send(
        {
            "type": "reply",
            "id": call["id"],
            "value": {
                "ok": False,
                "code": "cell",
                "message": "journal write refused",
            },
        }
    )
    wake = channel.wait_for(
        lambda f: f["type"] == "call" and f.get("method") == "cells.completed"
    )
    channel.send(
        {"type": "reply", "id": wake["id"], "value": {"ok": True, "value": None}}
    )
    channel.send(message)
    replay = channel.wait_for(
        lambda f: (
            f["type"] == "done"
            and f["id"] == "long"
            and f.get("status") != "backgrounded"
        )
    )
    assert replay["status"] == "ok"
    assert "could not be journaled" in replay["output"]
    assert "journal write refused" in replay["output"]
    assert replay["truncated"]
    if break_capture:
        assert "warning capture failed" in replay["output"]
