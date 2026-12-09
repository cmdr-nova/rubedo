"""End-to-end integration of the macOS-scoped `macos-messages` extension.

On macOS (`darwin`), the daemon installs `macos-messages`, exposes its Python
binding (`messages` / `MessagesError`), reads an in-scope synthetic `chat.db`,
and refuses out-of-scope reads and disabled sends. On non-macOS hosts, the
daemon omits `macos-messages` without quarantining it.
"""

import json
import sqlite3
import struct
import sys
import tempfile
from contextlib import closing
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, cell_output, python, text

APPLE_EPOCH_OFFSET = 978_307_200
NS_PER_SECOND = 1_000_000_000

SCHEMA = """
CREATE TABLE handle (
    ROWID INTEGER PRIMARY KEY,
    id TEXT NOT NULL,
    service TEXT NOT NULL
);
CREATE TABLE chat (
    ROWID INTEGER PRIMARY KEY,
    guid TEXT NOT NULL UNIQUE,
    style INTEGER,
    chat_identifier TEXT NOT NULL,
    service_name TEXT,
    display_name TEXT
);
CREATE TABLE chat_handle_join (
    chat_id INTEGER NOT NULL,
    handle_id INTEGER NOT NULL
);
CREATE TABLE message (
    ROWID INTEGER PRIMARY KEY,
    guid TEXT NOT NULL UNIQUE,
    text TEXT,
    attributedBody BLOB,
    handle_id INTEGER DEFAULT 0,
    date INTEGER DEFAULT 0,
    is_from_me INTEGER DEFAULT 0,
    item_type INTEGER DEFAULT 0,
    associated_message_type INTEGER DEFAULT 0,
    associated_message_guid TEXT,
    thread_originator_guid TEXT,
    cache_has_attachments INTEGER DEFAULT 0
);
CREATE TABLE chat_message_join (
    chat_id INTEGER NOT NULL,
    message_id INTEGER NOT NULL,
    message_date INTEGER DEFAULT 0
);
CREATE TABLE attachment (
    ROWID INTEGER PRIMARY KEY,
    filename TEXT,
    mime_type TEXT,
    transfer_name TEXT,
    total_bytes INTEGER DEFAULT 0
);
CREATE TABLE message_attachment_join (
    message_id INTEGER NOT NULL,
    attachment_id INTEGER NOT NULL
);
"""


def _attributed_body(content: str) -> bytes:
    payload = content.encode("utf-8")
    prefix = (
        bytes([len(payload)])
        if len(payload) < 0x80
        else b"\x81" + struct.pack("<H", len(payload))
    )
    return (
        b"\x04\x0bstreamtyped\x00NSString\x01\x94\x84\x01+" + prefix + payload + b"\x86"
    )


def _seed_db(path: Path) -> None:
    with closing(sqlite3.connect(path)) as db:
        db.executescript(SCHEMA)
        db.execute(
            "INSERT INTO handle (ROWID, id, service) VALUES "
            "(1, '+15551234567', 'iMessage'), (2, '+15559999999', 'iMessage')"
        )
        db.execute(
            "INSERT INTO chat"
            " (ROWID, guid, style, chat_identifier, service_name, display_name)"
            " VALUES "
            "(1, 'iMessage;-;+15551234567', 45, '+15551234567', 'iMessage', ''), "
            "(2, 'iMessage;-;+15559999999', 45, '+15559999999', 'iMessage', ''), "
            "(3, 'iMessage;+;chat42', 43, 'chat42', 'iMessage', 'Group')"
        )
        db.execute("INSERT INTO chat_handle_join VALUES (1, 1), (2, 2), (3, 1), (3, 2)")
        ts = (1_750_000_000 - APPLE_EPOCH_OFFSET) * NS_PER_SECOND
        db.execute(
            "INSERT INTO message"
            " (ROWID, guid, text, attributedBody, handle_id, date, is_from_me)"
            " VALUES "
            "(1, 'g-alice', NULL, ?, 1, ?, 0), "
            "(2, 'g-bob', 'secret from bob', NULL, 2, ?, 0), "
            "(3, 'g-group', 'secret from group', NULL, 1, ?, 0)",
            (
                _attributed_body("secret from alice"),
                ts,
                ts + NS_PER_SECOND,
                ts + 2 * NS_PER_SECOND,
            ),
        )
        db.execute(
            "INSERT INTO chat_message_join VALUES (1, 1, ?), (2, 2, ?), (3, 3, ?)",
            (ts, ts + NS_PER_SECOND, ts + 2 * NS_PER_SECOND),
        )
        db.commit()


PROBE_CELL = """
import json
status = await messages.status()
contacts = await messages.contacts()
chats = await messages.chats(query="wonder")
alice = await messages.read("alice")
hits = await messages.search("secret")
errors = {}
try:
    await messages.read("+15559999999")
except MessagesError as err:
    errors["read_out_of_scope"] = err.code
try:
    await messages.send("alice", "hello")
except MessagesError as err:
    errors["send_disabled"] = err.code
print(json.dumps({
    "status": status,
    "contacts": contacts,
    "chats": chats,
    "alice": alice,
    "hits": hits,
    "errors": errors,
}))
"""


def _seed_address_book(ab_dir: Path) -> None:
    ab_dir.mkdir(parents=True)
    with closing(sqlite3.connect(ab_dir / "AddressBook-v22.abcddb")) as db:
        db.executescript(
            """
            CREATE TABLE ZABCDRECORD (
                Z_PK INTEGER PRIMARY KEY,
                ZFIRSTNAME TEXT, ZLASTNAME TEXT, ZNICKNAME TEXT,
                ZORGANIZATION TEXT, ZNAME TEXT
            );
            CREATE TABLE ZABCDPHONENUMBER (
                Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZFULLNUMBER TEXT
            );
            CREATE TABLE ZABCDEMAILADDRESS (
                Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZADDRESS TEXT
            );
            """
        )
        db.execute(
            "INSERT INTO ZABCDRECORD VALUES"
            " (1, 'Alice', 'Wonder', '', '', ''),"
            " (2, 'Bob', 'Stranger', '', '', '')"
        )
        db.execute(
            "INSERT INTO ZABCDPHONENUMBER VALUES"
            " (1, 1, '(555) 123-4567'), (2, 2, '+15559999999')"
        )
        db.commit()


def test_macos_messages_platform_scoping_and_runtime_enforcement() -> None:
    def reply(request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        if last.get("type") == "function_call_output":
            return text("done")
        return python(PROBE_CELL)

    if sys.platform != "darwin":
        with Provider(reply) as provider, Albedo(provider, protocol="responses") as app:
            session = app.session()
            with app.api(
                f"/sessions/{session}/catalog?kind=extensions&limit=200"
            ) as response:
                rows = json.load(response)["discovery"]["candidates"]
            names = [
                row["preference_key"] for row in rows if row["kind"] == "extension"
            ]
            assert "macos-messages" not in names
        return

    with tempfile.TemporaryDirectory() as directory:
        db_path = Path(directory) / "chat.db"
        ab_dir = Path(directory) / "AddressBook"
        _seed_db(db_path)
        _seed_address_book(ab_dir)

        def configure(app: Albedo) -> None:
            (app.home / "extensions.json").write_text(
                json.dumps(
                    {
                        "models": {"refreshHours": 0},
                        "macos-messages": {
                            "readScope": "allowlist",
                            "sendScope": "disabled",
                            "allowRead": {"alice": "+15551234567"},
                            "databasePath": str(db_path),
                            "addressBookPath": str(ab_dir),
                        },
                    }
                )
            )

        with (
            Provider(reply) as provider,
            Albedo(provider, protocol="responses", prepare=configure) as app,
        ):
            session = app.session()
            app.patch_session(
                session, {"selection": {"extensions": {"macos-messages": True}}}
            )
            with app.api(
                f"/sessions/{session}/reload", {"target": "session"}
            ) as response:
                assert json.load(response)["session"]["state"] == "applied"
            before = len(provider.requests)
            app.prompt(session, "check messages").close()
            app.idle(session, timeout=60)
            requests = [entry["request"] for entry in provider.requests[before:]]
            raw_output = cell_output(
                next(
                    item["output"]
                    for item in reversed(requests[-1]["input"])
                    if item.get("type") == "function_call_output"
                )
            )
            observed = json.loads(raw_output)
            assert observed["status"]["db_readable"] is True
            assert observed["status"]["contacts_readable"] is True
            assert observed["status"]["read_scope"] == "allowlist"
            assert observed["status"]["send_scope"] == "disabled"
            assert [c["name"] for c in observed["contacts"]] == ["Alice Wonder"]
            assert [chat["guid"] for chat in observed["chats"]] == [
                "iMessage;-;+15551234567"
            ]
            assert observed["chats"][0]["alias"] == "alice"
            assert observed["chats"][0]["display_name"] == "Alice Wonder"
            assert observed["chats"][0]["participant_names"] == {
                "+15551234567": "Alice Wonder"
            }
            assert [msg["text"] for msg in observed["alice"]["messages"]] == [
                "secret from alice"
            ]
            assert observed["alice"]["messages"][0]["sender_name"] == "Alice Wonder"
            assert [hit["guid"] for hit in observed["hits"]] == ["g-alice"]
            assert observed["errors"] == {
                "read_out_of_scope": "denied",
                "send_disabled": "denied",
            }
