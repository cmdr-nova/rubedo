"""An ordinary HTTP client can recover identified chat without CLI or private APIs.

The one journey of a third-party client over the daemon's real HTTP and SSE:
create a session, send an input and resolve a lost acknowledgement, follow the
event stream, reconnect with the saved cursor, and read the durable history.
The documented routes, statuses and representations are fuzzed against
docs/openapi.yaml by openapi_fuzz_test.py.
"""

import contextlib
import http.client
import json
import threading
import urllib.parse
from typing import Any

import pytest

from harness import Albedo, Provider, Reply, operation_id, text


def read_json(response: http.client.HTTPResponse) -> dict[str, Any]:
    content_type = (response.getheader("Content-Type") or "").split(";", 1)[0]
    assert content_type == "application/json"
    payload = response.read(1048577)
    assert len(payload) <= 1048576
    return json.loads(payload)


def test_identified_chat_reconnects_and_reconciles_durable_history() -> None:
    requested = threading.Event()
    release = threading.Event()

    def reply(_: dict[str, Any]) -> Reply:
        requested.set()
        if not release.wait(20):
            raise AssertionError("consumer did not release provider")
        return text("ordinary HTTP answer")

    with (
        Provider(reply) as provider,
        Albedo(provider) as app,
        contextlib.ExitStack() as cleanup,
    ):
        cleanup.callback(release.set)
        address = urllib.parse.urlsplit(app.base)
        headers = {
            "Authorization": "Bearer " + app.connection["token"],
            "Content-Type": "application/json",
        }
        connection = http.client.HTTPConnection(
            address.hostname, address.port, timeout=20
        )
        cleanup.callback(connection.close)
        session_id = operation_id()
        intent = {
            "kind": "new",
            "workspace": str(app.workspace),
            "provider_profile": app.profile,
        }
        resource = f"/sessions/{session_id}"
        connection.request(
            "PUT", resource, json.dumps(intent), {**headers, "If-None-Match": "*"}
        )
        response = connection.getresponse()
        if response.status != 201:
            pytest.fail(
                f"session creation returned {response.status}: {response.read()!r}"
            )
        assert response.getheader("Location") == resource
        created = read_json(response)
        assert created["id"] == session_id
        assert created["creation"]["submitted"]["workspace"] == intent["workspace"]

        connection.request("GET", resource, headers=headers)
        snapshot = read_json(connection.getresponse())
        cursor = snapshot["cursor"]
        input_id = operation_id()
        input_resource = f"{resource}/inputs/{input_id}"
        message = {"kind": "message", "text": "ordinary HTTP question"}
        connection.request("PUT", input_resource, json.dumps(message), headers)
        accepted_response = connection.getresponse()
        assert accepted_response.status == 202
        accepted = read_json(accepted_response)
        assert accepted["id"] == input_id
        assert accepted["admission"] == "accepted"
        assert requested.wait(10), "input did not reach provider"

        # Resolve a lost acknowledgement through the resource itself.
        connection.request("GET", input_resource, headers=headers)
        assert read_json(connection.getresponse())["id"] == input_id
        connection.request("PUT", input_resource, json.dumps(message), headers)
        duplicate_response = connection.getresponse()
        assert duplicate_response.status == 202
        assert read_json(duplicate_response)["id"] == input_id

        query = urllib.parse.urlencode(
            {
                "after_generation": cursor["generation"],
                "after_seq": cursor["sequence"],
            }
        )
        stream = http.client.HTTPConnection(address.hostname, address.port, timeout=20)
        cleanup.callback(stream.close)
        stream.request(
            "GET",
            resource + "/events?" + query,
            headers={**headers, "Accept": "text/event-stream"},
        )
        response = stream.getresponse()
        assert response.status == 200
        content_type = (response.getheader("Content-Type") or "").split(";", 1)[0]
        assert content_type == "text/event-stream"
        release.set()
        consumed = cursor["sequence"]
        finished = False
        for line in response:
            if not line.startswith(b"data: "):
                continue
            assert len(line[6:].rstrip(b"\r\n")) <= 1048576
            batch = json.loads(line[6:])
            assert batch["generation"] == cursor["generation"]
            sequences = [event["sequence"] for event in batch["events"]]
            assert sequences == list(range(consumed + 1, consumed + 1 + len(sequences)))
            assert batch["cursor"] == (sequences[-1] if sequences else consumed)
            consumed = batch["cursor"]
            if any(event["type"] == "turn_completed" for event in batch["events"]):
                finished = True
                break
        assert finished, "watch closed without turn outcome"
        response.close()
        stream.close()

        # Reconnect with the saved pair, never an SSE transport ID.
        reconnect = http.client.HTTPConnection(
            address.hostname, address.port, timeout=20
        )
        cleanup.callback(reconnect.close)
        query = urllib.parse.urlencode(
            {"after_generation": cursor["generation"], "after_seq": consumed}
        )
        reconnect.request(
            "GET",
            resource + "/events?" + query,
            headers={**headers, "Accept": "text/event-stream"},
        )
        resumed = reconnect.getresponse()
        for line in resumed:
            if line.startswith(b"data: "):
                assert len(line[6:].rstrip(b"\r\n")) <= 1048576
                batch = json.loads(line[6:])
                assert batch["generation"] == cursor["generation"]
                assert not any(event["type"] == "reset" for event in batch["events"])
                assert all(event["sequence"] > consumed for event in batch["events"])
                break
        else:
            pytest.fail("reconnect closed without a batch")
        resumed.close()
        reconnect.close()

        connection.request("GET", resource + "/history", headers=headers)
        history = read_json(connection.getresponse())
        users = [entry for entry in history["items"] if entry["kind"] == "user"]
        assert [entry["input_id"] for entry in users] == [input_id]
        assert [
            part["text"]
            for entry in users
            for part in entry["content"]
            if part["kind"] == "text"
        ] == [message["text"]]
        assert "ordinary HTTP answer" in [
            part["text"]
            for entry in history["items"]
            for part in entry["content"]
            if part["kind"] == "text"
        ]
        connection.request("GET", input_resource, headers=headers)
        outcome = read_json(connection.getresponse())
        assert outcome["delivery"] == "committed"
        assert outcome["turn"]["state"] == "completed"
        assert len(provider.requests) == 1
