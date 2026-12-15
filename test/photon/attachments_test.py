"""Photon helper outbound attachment protobuf framing, upload/send RPC sequence,
error classification, and non-blocking session command queueing.

The defects: `SendAttachmentMessage` setting local `attachment_path` instead of
`attachment_guid` or omitting `client_message_id`, upload errors calling
`SendAttachmentMessage` or failing to report `upload_failed` (which would lock
the ledger reservation), transport errors on `SendAttachmentMessage` reporting a
definite refusal instead of uncertain delivery, or a slow upload blocking replay
`ack` lines on stdin. Driving `photon.session` against an in-process gRPC client
stub is the cheapest tier.
"""

import asyncio
import json
from pathlib import Path
from typing import cast

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from photon.session import (
    SEND_ATTACHMENT_TIMEOUT_SECONDS,
    UPLOAD_TIMEOUT_SECONDS,
    Session,
    build_send_attachment_payload,
    build_upload_attachment_payload,
    send,
)
from photon.wire import Client, Message, RpcError, field


class RecordingClient:
    """Fake Photon gRPC client recording unary calls, payloads, and timeouts."""

    def __init__(self, responses: list[Message | Exception]) -> None:
        self.responses = list(responses)
        self.calls: list[tuple[str, bytes, float]] = []

    async def unary(
        self, method: str, request: bytes, *, seconds: float = 10
    ) -> Message:
        self.calls.append((method, request, seconds))
        outcome = self.responses.pop(0)
        if isinstance(outcome, Exception):
            raise outcome
        return outcome


def _upload_response(guid: str) -> Message:
    return Message(field(1, field(1, guid)))


def _message_response(guid: str) -> Message:
    return Message(field(1, field(1, guid)))


@settings(max_examples=hypothesis_profiles.cases(40))
@given(
    filename=st.text(min_size=1, max_size=64),
    data=st.binary(min_size=1, max_size=4096),
)
def test_upload_attachment_payload_round_trips(filename: str, data: bytes) -> None:
    raw = build_upload_attachment_payload(filename, data)
    decoded = Message(raw)
    assert decoded.text(1) == filename
    assert decoded.binary(2) == data


@settings(max_examples=hypothesis_profiles.cases(40))
@given(
    chat=st.text(min_size=1, max_size=40),
    attachment_guid=st.text(min_size=1, max_size=40),
    filename=st.text(min_size=1, max_size=40),
    idempotency_key=st.text(min_size=1, max_size=40),
    reply_to=st.one_of(st.none(), st.text(min_size=1, max_size=40)),
    is_audio=st.booleans(),
)
def test_send_attachment_payload_uses_guid_and_optional_fields(
    chat: str,
    attachment_guid: str,
    filename: str,
    idempotency_key: str,
    reply_to: str | None,
    *,
    is_audio: bool,
) -> None:
    raw = build_send_attachment_payload(
        chat,
        attachment_guid,
        filename,
        idempotency_key=idempotency_key,
        reply_to_guid=reply_to,
        is_audio_message=is_audio,
    )
    decoded = Message(raw)
    assert decoded.text(1) == chat
    attachment = decoded.nested(2)
    # Tag 1 (local attachment_path) must stay unset; tag 2 (attachment_guid) is used.
    assert 1 not in attachment.fields
    assert attachment.text(2) == attachment_guid
    assert attachment.text(3) == filename
    if reply_to:
        assert decoded.nested(3).text(1) == reply_to
    else:
        assert 3 not in decoded.fields
    if is_audio:
        assert decoded.number(5) == 1
    else:
        assert 5 not in decoded.fields
    assert decoded.text(100) == idempotency_key


def test_send_attachment_uploads_then_sends_with_expected_timeouts(
    tmp_path: Path,
) -> None:
    staged = tmp_path / "payload.bin"
    staged.write_bytes(b"hello attachment")
    client = RecordingClient(
        [_upload_response("spc-att-123"), _message_response("spc-msg-456")]
    )
    command = {
        "op": "send_attachment",
        "id": 7,
        "path": str(staged),
        "filename": "report.pdf",
        "isAudioMessage": True,
        "idempotencyKey": "albedo-photon-send-1",
    }
    reply = asyncio.run(send(cast("Client", client), "any;-;+15550101111", command))
    assert reply == {"ok": True, "result": "spc-msg-456"}
    assert len(client.calls) == 2

    upload_method, upload_req, upload_timeout = client.calls[0]
    assert upload_method == "AttachmentService/UploadAttachment"
    assert upload_timeout == UPLOAD_TIMEOUT_SECONDS
    upload_msg = Message(upload_req)
    assert upload_msg.text(1) == "report.pdf"
    assert upload_msg.binary(2) == b"hello attachment"

    send_method, send_req, send_timeout = client.calls[1]
    assert send_method == "MessageService/SendAttachmentMessage"
    assert send_timeout == SEND_ATTACHMENT_TIMEOUT_SECONDS
    send_msg = Message(send_req)
    assert send_msg.text(1) == "any;-;+15550101111"
    assert send_msg.nested(2).text(2) == "spc-att-123"
    assert send_msg.nested(2).text(3) == "report.pdf"
    assert 3 not in send_msg.fields
    assert send_msg.number(5) == 1
    assert send_msg.text(100) == "albedo-photon-send-1"


@pytest.mark.parametrize("thread", [True, False])
def test_reply_attachment_threads_only_when_requested(
    tmp_path: Path, *, thread: bool
) -> None:
    staged = tmp_path / "reply.png"
    staged.write_bytes(b"\x89PNG\r\n\x1a\n")
    client = RecordingClient(
        [_upload_response("spc-att-r1"), _message_response("spc-msg-r1")]
    )
    command = {
        "op": "reply_attachment",
        "id": 9,
        "guid": "incoming-guid-1",
        "path": str(staged),
        "filename": "reply.png",
        "thread": thread,
        "isAudioMessage": False,
        "idempotencyKey": "albedo-photon-incoming-guid-1",
    }
    reply = asyncio.run(send(cast("Client", client), "any;-;+15550101111", command))
    assert reply == {"ok": True, "result": "spc-msg-r1"}
    send_msg = Message(client.calls[1][1])
    if thread:
        assert send_msg.nested(3).text(1) == "incoming-guid-1"
    else:
        assert 3 not in send_msg.fields
    assert 5 not in send_msg.fields


@pytest.mark.parametrize(
    ("failure", "expected_reason"),
    [
        (
            RpcError({"grpc-status": "3", "error-code": "invalidArgument"}),
            "invalidArgument",
        ),
        (TimeoutError(), "timeout"),
        (ConnectionError("reset"), "transportError"),
        (_upload_response(""), "transportError"),
    ],
)
def test_upload_failures_report_upload_failed_and_never_call_send(
    tmp_path: Path, failure: Message | Exception, expected_reason: str
) -> None:
    staged = tmp_path / "payload.bin"
    staged.write_bytes(b"bytes")
    client = RecordingClient([failure])
    command = {
        "op": "send_attachment",
        "id": 1,
        "path": str(staged),
        "filename": "file.bin",
        "idempotencyKey": "k",
    }
    reply = asyncio.run(send(cast("Client", client), "any;-;+15550101111", command))
    assert reply == {"ok": True, "result": {"upload_failed": expected_reason}}
    assert len(client.calls) == 1


def test_missing_or_empty_staged_file_reports_upload_failed(tmp_path: Path) -> None:
    empty = tmp_path / "empty.bin"
    empty.write_bytes(b"")
    for target in (tmp_path / "missing.bin", empty, tmp_path):
        client = RecordingClient([])
        command = {
            "op": "send_attachment",
            "id": 1,
            "path": str(target),
            "filename": "file.bin",
            "idempotencyKey": "k",
        }
        reply = asyncio.run(send(cast("Client", client), "any;-;+15550101111", command))
        assert reply == {
            "ok": True,
            "result": {"upload_failed": "could not read staged file"},
        }
        assert client.calls == []


@pytest.mark.parametrize(
    ("failure", "refused_code"),
    [
        (
            RpcError({"grpc-status": "3", "error-code": "invalidArgument"}),
            "invalidArgument",
        ),
        (
            RpcError({"grpc-status": "7", "error-code": "tokenBlocked"}),
            "tokenBlocked",
        ),
        (RpcError({"grpc-status": "14", "error-code": "invalidArgument"}), None),
        (ConnectionError("eof"), None),
        (_message_response(""), None),
    ],
)
def test_send_attachment_message_classifies_refusal_vs_uncertain(
    tmp_path: Path, failure: Message | Exception, refused_code: str | None
) -> None:
    staged = tmp_path / "payload.bin"
    staged.write_bytes(b"bytes")
    client = RecordingClient([_upload_response("spc-att-1"), failure])
    command = {
        "op": "send_attachment",
        "id": 1,
        "path": str(staged),
        "filename": "file.bin",
        "idempotencyKey": "k",
    }
    reply = asyncio.run(send(cast("Client", client), "any;-;+15550101111", command))
    if refused_code is not None:
        assert reply == {"ok": True, "result": {"refused": refused_code}}
    else:
        assert not reply["ok"]


def test_slow_attachment_upload_does_not_block_ack_commands(tmp_path: Path) -> None:
    staged = tmp_path / "payload.bin"
    staged.write_bytes(b"bytes")
    upload_started = asyncio.Event()
    release_upload = asyncio.Event()

    class SlowUploadClient:
        async def unary(
            self, method: str, _request: bytes, *, seconds: float = 10
        ) -> Message:
            assert seconds > 0
            if method == "AttachmentService/UploadAttachment":
                upload_started.set()
                await release_upload.wait()
                return _upload_response("spc-att-slow")
            return _message_response("spc-msg-slow")

    async def exercise() -> None:
        session = Session(cast("Client", SlowUploadClient()), "chat", {})
        session.waiting = 42
        reader = asyncio.StreamReader()
        worker = asyncio.create_task(session.process_sends())
        cmd_task = asyncio.create_task(session.commands(reader))
        try:
            reader.feed_data(
                (
                    json.dumps(
                        {
                            "op": "send_attachment",
                            "id": 1,
                            "path": str(staged),
                            "filename": "slow.bin",
                            "idempotencyKey": "k-slow",
                        }
                    )
                    + "\n"
                ).encode()
            )
            await asyncio.wait_for(upload_started.wait(), 5)
            # While the upload is in flight, ack must be processed immediately.
            ack_line = json.dumps({"op": "ack", "sequence": 42}) + "\n"
            reader.feed_data(ack_line.encode())
            await asyncio.wait_for(session.ack.wait(), 5)
            release_upload.set()
            reader.feed_eof()
            await asyncio.wait_for(cmd_task, 5)
            session.sends.put_nowait(None)
            await asyncio.wait_for(worker, 5)
        finally:
            cmd_task.cancel()
            worker.cancel()
            await asyncio.gather(cmd_task, worker, return_exceptions=True)

    asyncio.run(exercise())


@pytest.mark.parametrize(
    "bad_command",
    [
        {"op": "send_attachment", "id": 1, "filename": "a.txt", "idempotencyKey": "k"},
        {"op": "send_attachment", "id": 1, "path": "/tmp/a", "idempotencyKey": "k"},
        {"op": "send_attachment", "id": 1, "path": "/tmp/a", "filename": "a.txt"},
        {
            "op": "reply_attachment",
            "id": 1,
            "path": "/tmp/a",
            "filename": "a.txt",
            "idempotencyKey": "k",
        },
    ],
)
def test_commands_rejects_malformed_attachment_commands(
    bad_command: dict[str, object],
) -> None:
    async def run_bad() -> None:
        session = Session(cast("Client", RecordingClient([])), "chat", {})
        reader = asyncio.StreamReader()
        reader.feed_data((json.dumps(bad_command) + "\n").encode())
        reader.feed_eof()
        await session.commands(reader)

    with pytest.raises(ValueError, match="missing message target|invalid attachment"):
        asyncio.run(run_bad())
