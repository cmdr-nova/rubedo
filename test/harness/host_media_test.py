"""Host media shares capture limits but only its receipt crosses the link."""

import base64
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from typing import cast
from unittest.mock import patch

from kernel_owner_support import Kernel
from media_capture_support import IMAGE, PNG

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))

from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from albedo_api import HostMedia
from albedo_capture import MAX_CLIP_BYTES, MAX_IMAGE_BYTES, MAX_IMAGE_EDGE, Capture


def receipt(name: str, mime: str, size: int, edge: int = 0) -> HostMedia:
    return {
        "receipt": name,
        "mime_type": mime,
        "bytes": size,
        "width": edge,
        "height": edge,
    }


def wav(sample: int) -> bytes:
    return (
        b"RIFF\x26\x00\x00\x00WAVEfmt \x10\x00\x00\x00"
        b"\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00"
        b"\x02\x00\x10\x00data\x02\x00\x00\x00" + struct.pack("<h", sample)
    )


class HostMediaCaptureTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(28))
    @given(
        st.permutations(("png", "wav", "host-image", "host-video")), st.integers(1, 24)
    )
    def test_mixed_results_preserve_order_and_only_ship_local_clip_bytes(
        self, order: list[str], fps: int
    ) -> None:
        capture = Capture("cell", media=("audio/wav", "video/mp4"), max_fps=24)
        local_wav = wav(0)
        expected = {
            "png": PNG,
            "wav": {"clip": "digest"},
            "host-image": {"host_media": "image-receipt"},
            "host-video": {"host_media": "video-receipt", "fps": float(fps)},
        }
        for kind in order:
            if kind == "png":
                capture.attach(base64.b64decode(PNG))
            elif kind == "wav":
                capture.attach(local_wav)
            elif kind == "host-image":
                capture.attach_host(receipt("image-receipt", "image/png", 100, 5))
            else:
                capture.attach_host(receipt("video-receipt", "video/mp4", 100), fps)

        shipped = []

        def ship(cell: str, data: bytes) -> str:
            shipped.append((cell, data))
            return "digest"

        self.assertEqual(
            capture.encoded_images(ship), [expected[kind] for kind in order]
        )
        self.assertEqual(shipped, [("cell", local_wav)])
        with (
            tempfile.TemporaryDirectory() as temp,
            patch("albedo_capture.SPILL_DIR", temp),
        ):
            with self.assertRaisesRegex(ValueError, "another cell"):
                capture.attach_host(receipt("fifth", "image/png", 100, 5))
            self.assertEqual(list(Path(temp).iterdir()), [])
            note = capture.attach(wav(1))
            self.assertIn("saved to", note)
            self.assertEqual(
                [path.read_bytes() for path in Path(temp).iterdir()], [wav(1)]
            )
        self.assertEqual(
            capture.encoded_images(ship), [expected[kind] for kind in order]
        )

    @settings(max_examples=hypothesis_profiles.cases(54))
    @given(
        st.sampled_from(
            (
                "mime",
                "text",
                "edge",
                "pixels",
                "image-bytes",
                "media",
                "fps-on-image",
                "fps-max",
                "fps-unset",
                "fps-zero",
                "clip-bytes",
                "clip-cap",
                "clip-budget",
                "image-budget",
                "request-room",
            )
        ),
        st.integers(1, 128),
    )
    def test_rejected_host_receipts_do_not_change_the_capture(
        self, limit: str, n: int
    ) -> None:
        picture = receipt("picture", "image/jpeg", n, n)
        video = receipt("video", "video/mp4", n)
        capture = Capture("cell", media=("audio/wav", "video/mp4"), max_fps=n)
        item, fps = picture, None
        if limit == "mime":
            item = receipt("unknown", "image/gif", n, n)
        elif limit == "text":
            capture = Capture("cell", text_only=True)
        elif limit == "edge":
            item = receipt("wide", "image/png", n, MAX_IMAGE_EDGE + n)
        elif limit == "pixels":
            item = receipt("large", "image/png", n, 7_000 + n)
        elif limit == "image-bytes":
            item = receipt("large", "image/png", MAX_IMAGE_BYTES + n, 5)
        elif limit == "media":
            capture, item = Capture("cell"), video
        elif limit == "fps-on-image":
            fps = n
        elif limit == "fps-max":
            item, fps = video, n + 1
        elif limit == "fps-unset":
            capture, item, fps = Capture("cell", media=("video/mp4",)), video, n
        elif limit == "fps-zero":
            item, fps = video, 0
        elif limit == "clip-bytes":
            item = receipt("large", "video/mp4", MAX_CLIP_BYTES + n)
        elif limit == "clip-cap":
            capture = Capture("cell", media=("video/mp4",), max_clip_bytes=n - 1)
            item = video
        elif limit == "clip-budget":
            for i in (1, 2):
                capture.attach_host(receipt(f"large-{i}", "video/mp4", MAX_CLIP_BYTES))
            item = video
        elif limit == "image-budget":
            capture.attach_host(receipt("large", "image/png", MAX_IMAGE_BYTES, 5))
        elif limit == "request-room":
            capture = Capture("cell", media=("audio/wav", "video/mp4"), clip_room=64)
            capture.attach(wav(2))  # 46 bytes take 64 bytes as base64.
            item = video

        before = capture.encoded_images()
        room = capture.room_left()
        with self.assertRaises(ValueError):
            capture.attach_host(item, fps)
        self.assertEqual(capture.encoded_images(), before)
        self.assertEqual(capture.room_left(), room)


class HostMediaKernelTest(unittest.TestCase):
    def test_nested_cell_sends_async_receipts_only_in_its_own_result(self) -> None:
        child = (
            """
import asyncio
await asyncio.create_task(discord.show_media('discord-ref', fps=2))
"""
            + IMAGE
        )
        finished_images = []
        requested = []

        def host(method: str, args: object) -> object:
            if method == "cells.prepare":
                return {"id": "saved-copy", "source": child}
            if method == "cells.started":
                return None
            if method == "discord.show_media":
                requested.append(args)
                return receipt("daemon-receipt", "video/mp4", 120)
            if method == "cells.finish":
                finished_images.append(
                    cast("dict[str, dict[str, object]]", args)["outcome"]["images"]
                )
                return None
            self.fail(f"unexpected host call: {method}")

        kernel = Kernel(modules=("discord",), host=host)
        self.addCleanup(kernel.close)
        done = kernel.execute(
            "await cells.run('saved')", media=["video/mp4"], max_fps=10
        )
        self.assertEqual(done["status"], "ok", done["output"])
        self.assertEqual(requested, [{"cell_id": "saved-copy", "ref": "discord-ref"}])
        self.assertEqual(
            finished_images, [[{"host_media": "daemon-receipt", "fps": 2.0}, PNG]]
        )
        self.assertEqual(done["images"], [PNG])

    def test_background_claim_waits_for_the_terminal_finish_to_include_receipts(
        self,
    ) -> None:
        def host(method: str, args: object) -> object:
            if method == "discord.show_media":
                attachment = cast("dict[str, str]", args)
                self.assertEqual(attachment["cell_id"], "running")
                return receipt(attachment["ref"] + "-receipt", "image/png", 80, 2)
            return None

        kernel = Kernel(modules=("discord",), host=host)
        self.addCleanup(kernel.close)
        kernel.send(
            {
                "type": "execute",
                "id": "running",
                "durable": True,
                "code": (
                    IMAGE
                    + "await discord.show_media('first')\n"
                    + "await discord.show_media('second')"
                ),
            }
        )
        kernel.answer(
            kernel.wait_for(lambda frame: frame.get("method") == "cells.started")
        )
        kernel.answer(
            kernel.wait_for(lambda frame: frame.get("method") == "discord.show_media")
        )
        second = kernel.wait_for(
            lambda frame: frame.get("method") == "discord.show_media"
        )
        kernel.send({"type": "cell_claim", "id": "claim", "cell": "running"})
        claim = kernel.wait_for(
            lambda frame: frame["type"] == "cell_claim" and frame["id"] == "claim"
        )
        self.assertEqual(claim["done"]["status"], "backgrounded")
        self.assertEqual(claim["done"]["images"], [PNG])
        kernel.answer(second)
        finish = kernel.wait_for(lambda frame: frame.get("method") == "cells.finish")
        kernel.answer(finish)
        self.assertEqual(finish["args"]["outcome"]["status"], "ok")
        self.assertEqual(
            finish["args"]["outcome"]["images"],
            [PNG, {"host_media": "first-receipt"}, {"host_media": "second-receipt"}],
        )


if __name__ == "__main__":
    unittest.main()
