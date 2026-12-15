"""Python kernel plugin validation and chunked staging for Photon attachments.

The defects: chunked reads dropping, duplicating, or mis-ordering bytes across
chunk boundaries, failing to discard partially staged uploads when a later chunk
fails, accepting non-regular files, missing `name=` on raw bytes, unsafe
filenames, or oversized payloads before contacting the host, or forwarding wrong
wire keys for `send_file` and `reply_file`. Testing `photon.setup` against an
in-process `Host` stub is the cheapest tier because no subprocess or daemon
state is needed.
"""

import asyncio
import base64
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from typing import cast

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))

import hypothesis_profiles
from albedo_api import HostError, PythonApi
from albedo_plugins import photon as photon_plugin


class FakeHost:
    def __init__(self, *, fail_at_chunk: int | None = None) -> None:
        self.calls: list[tuple[str, dict[str, object]]] = []
        self.staged: dict[str, bytearray] = {}
        self.fail_at_chunk = fail_at_chunk
        self.chunks_seen = 0

    async def __call__(self, method: str, args: dict[str, object]) -> object:
        self.calls.append((method, dict(args)))
        if method == "photon.stage_attachment":
            self.chunks_seen += 1
            if self.fail_at_chunk == self.chunks_seen:
                raise HostError("photon", "disk full")
            raw = base64.b64decode(str(args["data"]), validate=True)
            offset = args["offset"]
            assert type(offset) is int
            upload_id = args.get("upload_id")
            if upload_id is None:
                assert offset == 0
                upload_id = f"{len(self.staged) + 1:032x}"
                self.staged[upload_id] = bytearray(raw)
            else:
                assert isinstance(upload_id, str)
                buf = self.staged[upload_id]
                assert len(buf) == offset
                buf.extend(raw)
            return upload_id
        if method == "photon.discard_attachment":
            upload_id = str(args["upload_id"])
            self.staged.pop(upload_id, None)
            return None
        if method == "photon.send_file":
            return "sent-file-guid"
        if method == "photon.reply_file":
            return "reply-file-guid"
        raise AssertionError(f"unexpected host method {method}")


def _binding(
    host: FakeHost,
) -> tuple[photon_plugin.Photon, type[photon_plugin.PhotonError]]:
    ns = photon_plugin.setup(cast("PythonApi", SimpleNamespace(host=host)))
    return (
        cast("photon_plugin.Photon", ns["photon"]),
        cast("type[photon_plugin.PhotonError]", ns["PhotonError"]),
    )


@settings(max_examples=hypothesis_profiles.cases(35))
@given(
    payload=st.binary(min_size=1, max_size=256),
    chunk_size=st.integers(min_value=1, max_value=32),
    from_path=st.booleans(),
    audio=st.booleans(),
)
def test_send_file_chunked_staging_preserves_arbitrary_payloads(
    payload: bytes,
    chunk_size: int,
    *,
    from_path: bool,
    audio: bool,
) -> None:
    original_chunk = photon_plugin.STAGE_CHUNK_BYTES
    photon_plugin.STAGE_CHUNK_BYTES = chunk_size
    try:
        host = FakeHost()
        binding, _ = _binding(host)
        if from_path:
            with tempfile.TemporaryDirectory() as tmp:
                source = Path(tmp) / "report.pdf"
                source.write_bytes(payload)
                receipt = asyncio.run(binding.send_file(source, key="k-1", audio=audio))
        else:
            receipt = asyncio.run(
                binding.send_file(payload, name="report.pdf", key="k-1", audio=audio)
            )
    finally:
        photon_plugin.STAGE_CHUNK_BYTES = original_chunk

    assert receipt == "sent-file-guid"
    expected_chunks = (len(payload) + chunk_size - 1) // chunk_size
    stage_calls = [c for c in host.calls if c[0] == "photon.stage_attachment"]
    assert len(stage_calls) == expected_chunks
    upload_id = str(host.calls[-1][1]["upload_id"])
    assert bytes(host.staged[upload_id]) == payload
    assert host.calls[-1] == (
        "photon.send_file",
        {
            "upload_id": upload_id,
            "filename": "report.pdf",
            "audio": audio,
            "key": "k-1",
        },
    )


def test_send_file_path_allows_name_override(tmp_path: Path) -> None:
    source = tmp_path / "tmp123.bin"
    source.write_bytes(b"pdf-bytes")
    host = FakeHost()
    binding, _ = _binding(host)
    receipt = asyncio.run(binding.send_file(str(source), name="summary.pdf"))
    assert receipt == "sent-file-guid"
    assert host.calls[-1][1]["filename"] == "summary.pdf"
    assert "key" not in host.calls[-1][1]
    assert host.calls[-1][1]["audio"] is False


@pytest.mark.parametrize(
    "raw_input",
    [b"hello bytes", bytearray(b"hello bytes"), memoryview(b"hello bytes")],
)
def test_reply_file_accepts_bytes_buffers_and_forwards_thread_and_audio(
    raw_input: bytes | bytearray | memoryview,
) -> None:
    host = FakeHost()
    binding, _ = _binding(host)
    receipt = asyncio.run(
        binding.reply_file(
            "incoming-1",
            raw_input,
            name="note.m4a",
            thread=True,
            audio=True,
        )
    )
    assert receipt == "reply-file-guid"
    upload_id = str(host.calls[-1][1]["upload_id"])
    assert bytes(host.staged[upload_id]) == b"hello bytes"
    assert host.calls[-1] == (
        "photon.reply_file",
        {
            "guid": "incoming-1",
            "upload_id": upload_id,
            "filename": "note.m4a",
            "thread": True,
            "audio": True,
        },
    )


def test_mid_chunk_failure_discards_staged_upload(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(photon_plugin, "STAGE_CHUNK_BYTES", 4)
    host = FakeHost(fail_at_chunk=2)
    binding, photon_error = _binding(host)
    with pytest.raises(photon_error, match="disk full"):
        asyncio.run(binding.send_file(b"1234567890", name="part.bin"))
    methods = [method for method, _ in host.calls]
    assert methods == [
        "photon.stage_attachment",
        "photon.stage_attachment",
        "photon.discard_attachment",
    ]
    assert host.staged == {}


def test_validation_rejects_bad_inputs_with_photon_error(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    host = FakeHost()
    binding, photon_error = _binding(host)
    empty_file = tmp_path / "empty.txt"
    empty_file.write_bytes(b"")
    valid_file = tmp_path / "ok.txt"
    valid_file.write_bytes(b"ok")

    bad_calls = [
        binding.send_file(b"abc"),
        binding.send_file(b"", name="a.txt"),
        binding.send_file(b"abc", name=""),
        binding.send_file(b"abc", name="   "),
        binding.send_file(b"abc", name=".."),
        binding.send_file(b"abc", name="a/b.txt"),
        binding.send_file(b"abc", name="a\\b.txt"),
        binding.send_file(b"abc", name="a\nb.txt"),
        binding.send_file(b"abc", name="x" * 256),
        binding.send_file(empty_file),
        binding.send_file(tmp_path),
        binding.send_file(tmp_path / "does-not-exist.txt"),
        binding.send_file(valid_file, key="   "),
        binding.send_file(valid_file, audio=cast("bool", cast("object", 1))),
        binding.send_file(cast("bytes", cast("object", 123)), name="a.txt"),
        binding.reply_file("   ", valid_file),
        binding.reply_file(
            "in-1", valid_file, thread=cast("bool", cast("object", "yes"))
        ),
    ]
    for call in bad_calls:
        with pytest.raises(photon_error):
            asyncio.run(call)
    assert host.calls == []

    monkeypatch.setattr(photon_plugin, "MAX_ATTACHMENT_BYTES", 8)
    big_file = tmp_path / "big.bin"
    big_file.write_bytes(b"123456789")
    for call in (
        binding.send_file(b"123456789", name="big.bin"),
        binding.send_file(big_file),
    ):
        with pytest.raises(photon_error, match="25 MiB"):
            asyncio.run(call)
    assert host.calls == []
