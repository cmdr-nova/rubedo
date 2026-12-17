"""Catch retained image leaks and premature release during nested delivery.

The daemon cannot inspect archived captures or pause/refuse cells.finish, so
these checks use the real kernel through the shared owner channel.
"""

import contextlib
from typing import Any, Self, override

from kernel_owner_support import OwnerChannel
from media_capture_support import IMAGE, PNG

INSPECT = """
import albedo_cells as kernel

def capture_state(id):
    capture = kernel.ARCHIVES[id]
    return {'images': len(capture.images), 'text': str(output.read(id))}

def finished_images():
    return {id: len(done['images']) for id, done in kernel.FINISHED.items()}
"""


class Owner(contextlib.ExitStack):
    @override
    def __enter__(self) -> Self:
        super().__enter__()
        try:
            self.channel = OwnerChannel([])
            self.callback(self.channel.close)
            assert self.channel.recv()["type"] == "ready"
            self.execute("setup", INSPECT)
        except BaseException:
            self.close()
            raise
        return self

    def execute(self, id: str, code: str) -> dict[str, Any]:
        self.channel.send({"type": "execute", "id": id, "code": code})
        return self.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == id
        )

    def state(self, id: str) -> dict[str, Any]:
        reply = self.channel.invoke("inspect-" + id, name="capture_state", args=[id])
        assert reply["ok"]
        return reply["value"]

    def acknowledge(
        self, call: dict[str, Any], value: Any = None, refused: bool = False
    ) -> None:
        answer = (
            {"ok": False, "code": "refused", "message": "finish refused"}
            if refused
            else {"ok": True, "value": value}
        )
        self.channel.send({"type": "reply", "id": call["id"], "value": answer})

    def finish_call(self) -> dict[str, Any]:
        started = self.channel.wait_for(
            lambda frame: frame.get("method") == "cells.started"
        )
        self.acknowledge(started)
        return self.channel.wait_for(
            lambda frame: frame.get("method") == "cells.finish"
        )


def test_delivered_success_error_and_cancellation_release_images() -> None:
    with Owner() as owner:
        for status, ending in (
            ("ok", ""),
            ("error", "raise ValueError('execution failed')"),
            ("interrupted", "raise __import__('asyncio').CancelledError()"),
        ):
            done = owner.execute(status, IMAGE + "print('retained text')\n" + ending)
            assert done["status"] == status
            assert done["images"] == [PNG]
            state = owner.state(status)
            assert state["images"] == 0
            assert "retained text" in state["text"]


def test_nested_images_wait_for_acknowledgement_and_survive_refusal() -> None:
    with Owner() as owner:
        for refused in (False, True):
            child = f"child-{refused}"
            parent = "parent-" + child
            owner.channel.send(
                {
                    "type": "execute",
                    "id": parent,
                    "code": "await cells.run('saved')",
                }
            )
            prepare = owner.channel.wait_for(
                lambda frame: frame.get("method") == "cells.prepare"
            )
            owner.acknowledge(
                prepare,
                {"id": child, "source": IMAGE + "raise ValueError('child failed')"},
            )
            finish = owner.finish_call()
            assert finish["args"]["outcome"]["status"] == "error"
            assert finish["args"]["outcome"]["images"] == [PNG]
            assert owner.state(child)["images"] == 1
            assert owner.state(parent)["images"] == 1
            owner.acknowledge(finish, refused=refused)
            done = owner.channel.wait_for(
                lambda frame, parent=parent: (
                    frame["type"] == "done" and frame["id"] == parent
                )
            )
            assert done["images"] == [PNG]
            assert owner.state(child)["images"] == int(refused)
            assert owner.state(parent)["images"] == 0


def test_replays_keep_images_within_a_budget_newest_first() -> None:
    with Owner() as owner:
        owner.execute("budget", f"kernel.FINISHED_IMAGE_BYTES = {len(PNG) * 2}")
        for id in ("first", "second", "third"):
            assert owner.execute(id, IMAGE)["images"] == [PNG]
        reply = owner.channel.invoke("finished", name="finished_images")
        assert {id: reply["value"][id] for id in ("first", "second", "third")} == {
            "first": 0,
            "second": 1,
            "third": 1,
        }
        owner.channel.send({"type": "execute", "id": "first", "code": "unused"})
        replayed = owner.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == "first"
        )
        assert replayed["images"] == []
        assert "1 image(s) not kept for a replayed result" in replayed["output"]
        assert "attached image/png" in replayed["value"]
