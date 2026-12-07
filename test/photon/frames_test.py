"""Generated inputs exercise frame byte budgets, HEIF brands and UTF-16 offsets."""

import json
import unittest

from hypothesis import given
from hypothesis import strategies as st

import hypothesis_profiles  # noqa: F401 -- load the repository profile.
from photon.content import Incoming, event_frame, format_message, is_heif
from photon.wire import Message


class FrameTests(unittest.TestCase):
    @given(st.text(alphabet="aΩ🐈", min_size=1, max_size=30))
    def test_nested_styles_leave_examples_literal(self, body: str) -> None:
        source = f"**_🌱{body}_ and `*example*`**\n~~~\n**code**\n~~~"
        plain, wire = format_message(source)
        self.assertEqual(plain, f"🌱{body} and `*example*`\n~~~\n**code**\n~~~")
        rendered = plain.encode("utf-16-le")
        covered = {}
        for raw in Message(wire).fields[8]:
            assert isinstance(raw, bytes)
            span = Message(raw)
            start = span.number(2) * 2
            covered[span.text(1)] = rendered[start : start + 2 * span.number(3)].decode(
                "utf-16-le"
            )
        self.assertEqual(
            covered, {"bold": f"🌱{body} and `*example*`", "italic": f"🌱{body}"}
        )

    @given(
        st.text(max_size=20),
        st.text(max_size=500),
        st.integers(100, 500),
        st.integers(60, 250),
        st.lists(
            st.text(alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZ", max_size=120), max_size=5
        ),
    )
    def test_event_budget(
        self, guid: str, text: str, frame: int, limit: int, images: list[str]
    ) -> None:
        source = Incoming(guid=guid, text=text, images=images)
        line = event_frame(0, source, {"frame": frame, "guid": 18, "text": limit})
        self.assertLessEqual(len(line.encode()), frame)
        payload = json.loads(line)
        if len(guid.encode()) > 18:
            self.assertTrue(payload["lost"])
        elif msg := payload["message"]:
            self.assertEqual(msg["guid"], guid)
            self.assertLessEqual(len(msg["text"].encode()), limit)
            if images and not msg["images"]:
                self.assertIn("[Image attachments omitted:", msg["text"])
            if msg["text"] != text and not msg["text"].endswith(text):
                self.assertIn("[Message truncated:", msg["text"])

    @given(
        st.text(alphabet="aé😀", max_size=40),
        st.text(alphabet="Ω🐈a", min_size=1, max_size=40),
    )
    def test_utf16_offsets(self, prefix: str, body: str) -> None:
        text, formats = format_message(prefix + " ***" + body + "***")
        self.assertEqual(text, prefix + " " + body)
        for raw in Message(formats).fields[8]:
            assert isinstance(raw, bytes)
            span = Message(raw)
            self.assertEqual(
                text.encode("utf-16-le")[2 * span.number(2) :][
                    : 2 * span.number(3)
                ].decode("utf-16-le"),
                body,
            )

    @given(
        st.lists(
            st.sampled_from([b"heic", b"iso8", b"junk", b"mif1"]),
            min_size=2,
            max_size=12,
        ),
        st.integers(0, 80),
    )
    def test_heif_box_boundaries(self, brands: list[bytes], cut: int) -> None:
        length = 8 + 4 * len(brands)
        data = (length.to_bytes(4) + b"ftyp" + b"".join(brands) + b"heic")[:cut]
        expected = cut >= 16 and any(
            b in (b"heic", b"mif1")
            for i, b in enumerate(brands)
            if i != 1 and 12 + i * 4 <= cut
        )
        self.assertEqual(is_heif(data), expected)
