"""Unit and property tests for the macOS Messages helper (`albedo_macos_messages`)."""

import datetime
import sqlite3
import struct
import tempfile
from contextlib import closing
from pathlib import Path

from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_macos_messages as helper
import hypothesis_profiles

SCHEMA = """
CREATE TABLE handle (
    ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL,
    service TEXT NOT NULL
);
CREATE TABLE chat (
    ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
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
    ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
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
    ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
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


def encode_typedstream(text: str) -> bytes:
    """Build an Apple NSArchiver typedstream attributedBody blob for `text`."""
    payload = text.encode("utf-8")
    length = len(payload)
    if length < 0x80:
        header = bytes([length])
    elif length <= 0xFFFF:
        header = b"\x81" + struct.pack("<H", length)
    else:
        header = b"\x82" + struct.pack("<I", length)
    return (
        b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84"
        b"\x12NSAttributedString\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84"
        b"\x08NSString\x01\x94\x84\x01+" + header + payload + b"\x86\x84\x02iI\x01"
    )


def _seed_sample_db(path: Path) -> None:
    with closing(sqlite3.connect(path)) as db:
        db.executescript(SCHEMA)
        db.execute(
            "INSERT INTO handle (ROWID, id, service) VALUES "
            "(1, '+15551234567', 'iMessage'), "
            "(2, 'bob@example.com', 'iMessage'), "
            "(3, '+15550000001', 'SMS')"
        )
        db.execute(
            "INSERT INTO chat"
            " (ROWID, guid, style, chat_identifier, service_name, display_name)"
            " VALUES "
            "(1, 'iMessage;-;+15551234567', 45, '+15551234567', 'iMessage', ''), "
            "(2, 'iMessage;-;bob@example.com', 45, 'bob@example.com', 'iMessage', ''), "
            "(3, 'iMessage;+;chat999', 43, 'chat999', 'iMessage', 'Weekend Crew')"
        )
        db.execute(
            "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES "
            "(1, 1), (2, 2), (3, 1), (3, 2)"
        )
        base_ns = (1_750_000_000 - helper.APPLE_EPOCH_OFFSET) * helper.NS_PER_SECOND
        insert_msg = (
            "INSERT INTO message"
            " (ROWID, guid, text, attributedBody, handle_id, date,"
            " is_from_me, cache_has_attachments)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        )
        db.execute(insert_msg, (1, "m-1", "Hey from Alice", None, 1, base_ns, 0, 0))
        db.execute(
            insert_msg,
            (
                2,
                "m-2",
                None,
                encode_typedstream("Attributed body secret 🍕"),
                1,
                base_ns + 60 * helper.NS_PER_SECOND,
                0,
                1,
            ),
        )
        db.execute(
            "INSERT INTO message"
            " (ROWID, guid, text, attributedBody, handle_id, date, is_from_me,"
            " associated_message_type, associated_message_guid)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                3,
                "m-3",
                'Loved "Attributed body secret 🍕"',
                None,
                0,
                base_ns + 90 * helper.NS_PER_SECOND,
                1,
                2000,
                "p:0/m-2",
            ),
        )
        insert_plain = (
            "INSERT INTO message"
            " (ROWID, guid, text, attributedBody, handle_id, date, is_from_me)"
            " VALUES (?, ?, ?, ?, ?, ?, ?)"
        )
        db.execute(
            insert_plain,
            (
                4,
                "m-4",
                "Private Bob message",
                None,
                2,
                base_ns + 120 * helper.NS_PER_SECOND,
                0,
            ),
        )
        db.execute(
            insert_plain,
            (
                5,
                "m-5",
                "Group chat secret",
                None,
                1,
                base_ns + 180 * helper.NS_PER_SECOND,
                0,
            ),
        )
        db.execute(
            "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES "
            "(1, 1, ?), (1, 2, ?), (1, 3, ?), (2, 4, ?), (3, 5, ?)",
            (
                base_ns,
                base_ns + 60 * helper.NS_PER_SECOND,
                base_ns + 90 * helper.NS_PER_SECOND,
                base_ns + 120 * helper.NS_PER_SECOND,
                base_ns + 180 * helper.NS_PER_SECOND,
            ),
        )
        db.execute(
            "INSERT INTO attachment"
            " (ROWID, filename, mime_type, transfer_name, total_bytes)"
            " VALUES (1, '~/Library/Messages/Attachments/ab/photo.jpg',"
            " 'image/jpeg', 'photo.jpg', 12345)"
        )
        db.execute(
            "INSERT INTO message_attachment_join"
            " (message_id, attachment_id) VALUES (2, 1)"
        )
        db.commit()


@settings(max_examples=hypothesis_profiles.cases(100))
@given(st.text(min_size=1, max_size=400))
def test_decode_attributed_body_round_trip(message_text: str) -> None:
    blob = encode_typedstream(message_text)
    assert helper.decode_attributed_body(blob) == message_text


@settings(max_examples=hypothesis_profiles.cases(80))
@given(st.binary(max_size=128))
def test_decode_attributed_body_never_crashes_on_arbitrary_bytes(blob: bytes) -> None:
    decoded = helper.decode_attributed_body(blob)
    assert decoded is None or isinstance(decoded, str)


@settings(max_examples=hypothesis_profiles.cases(80))
@given(
    st.integers(min_value=1_000_000_000, max_value=2_000_000_000),
    st.booleans(),
)
def test_apple_date_round_trip(unix_seconds: int, nanoseconds: bool) -> None:
    apple_seconds = unix_seconds - helper.APPLE_EPOCH_OFFSET
    raw = apple_seconds * helper.NS_PER_SECOND if nanoseconds else apple_seconds
    iso = helper.apple_date_to_iso(raw)
    assert iso is not None
    expected = (
        datetime.datetime.fromtimestamp(unix_seconds, tz=datetime.UTC)
        .isoformat(timespec="seconds")
        .replace("+00:00", "Z")
    )
    assert iso == expected
    assert helper.iso_to_apple_date(iso, nanoseconds=nanoseconds) == raw


@settings(max_examples=hypothesis_profiles.cases(80))
@given(
    st.sampled_from(["chat", "handle"]),
    st.text(min_size=1, max_size=80),
    st.text(min_size=1, max_size=200),
    st.sampled_from([None, "iMessage", "SMS"]),
)
def test_build_send_argv_isolates_untrusted_inputs_after_double_dash(
    target_kind: str, target: str, text: str, service: str | None
) -> None:
    argv = helper.build_send_argv(
        target_kind=target_kind, target=target, text=text, service=service
    )
    assert argv[0] == helper.OSASCRIPT_PATH
    assert argv[1] == "-e"
    assert argv[3] == "--"
    assert argv[2] in (helper.SEND_CHAT_SCRIPT, helper.SEND_HANDLE_SCRIPT)
    assert argv[4] == target
    assert argv[5] == text


def test_scoped_chats_read_and_search_against_synthetic_chat_db() -> None:
    with tempfile.TemporaryDirectory() as directory:
        db_path = Path(directory) / "chat.db"
        _seed_sample_db(db_path)
        scope = {
            "mode": "allowlist",
            "handles": ["+15551234567"],
            "guids": [],
            "group_ids": [],
        }

        status = helper.handle_status({"db_path": str(db_path)})
        assert status["db_readable"] is True
        assert status["db_error"] is None

        chats = helper.handle_chats(
            {"db_path": str(db_path), "limit": 20, "scope": scope}
        )["chats"]
        assert isinstance(chats, list)
        assert [chat["guid"] for chat in chats] == ["iMessage;-;+15551234567"]

        history = helper.handle_read(
            {
                "db_path": str(db_path),
                "handle": "+15551234567",
                "limit": 20,
                "scope": scope,
            }
        )
        messages = history["messages"]
        assert isinstance(messages, list)
        assert [item["text"] for item in messages] == [
            "Hey from Alice",
            "Attributed body secret 🍕",
            'Loved "Attributed body secret 🍕"',
        ]
        assert messages[1]["attachments"] == [
            {"name": "photo.jpg", "mime_type": "image/jpeg", "bytes": 12345}
        ]
        assert messages[2]["reaction"] == {
            "action": "added",
            "kind": "loved",
            "target_guid": "p:0/m-2",
        }

        # Search finds attributedBody text in Alice's DM and never leaks other chats.
        matches = helper.handle_search(
            {"db_path": str(db_path), "query": "secret", "limit": 20, "scope": scope}
        )["matches"]
        assert isinstance(matches, list)
        assert [item["guid"] for item in matches] == ["m-2"]


def test_send_translates_automation_denial_and_passes_clean_argv() -> None:
    recorded: list[list[str]] = []

    def ok_runner(argv: list[str], _timeout: float) -> tuple[int, str, str]:
        recorded.append(argv)
        return 0, "SMS", ""

    result = helper.handle_send(
        {
            "target_kind": "handle",
            "target": "+15551234567",
            "service": "SMS",
            "text": 'hello "world"',
        },
        ok_runner,
    )
    assert result["sent"] is True
    assert result["service"] == "SMS"
    assert recorded[0][4:] == ["+15551234567", 'hello "world"', "SMS"]

    def auto_runner(argv: list[str], _timeout: float) -> tuple[int, str, str]:
        recorded.append(argv)
        return 0, "iMessage", ""

    auto_result = helper.handle_send(
        {
            "target_kind": "handle",
            "target": "+15551234567",
            "text": "auto route",
        },
        auto_runner,
    )
    assert auto_result["service"] == "iMessage"
    assert recorded[1][4:] == ["+15551234567", "auto route", "auto"]

    def denied_runner(_argv: list[str], _timeout: float) -> tuple[int, str, str]:
        return (
            1,
            "",
            "execution error: Not authorized to send Apple events to Messages. (-1743)",
        )

    try:
        helper.handle_send(
            {
                "target_kind": "chat",
                "target": "iMessage;-;+15551234567",
                "text": "hi",
            },
            denied_runner,
        )
    except helper.MessagesHelperError as error:
        assert error.code == "automation_denied"
        assert "Automation" in error.message
    else:
        raise AssertionError("expected automation_denied error")


ADDRESS_BOOK_SCHEMA = """
CREATE TABLE ZABCDRECORD (
    Z_PK INTEGER PRIMARY KEY,
    ZFIRSTNAME TEXT,
    ZLASTNAME TEXT,
    ZNICKNAME TEXT,
    ZORGANIZATION TEXT,
    ZNAME TEXT
);
CREATE TABLE ZABCDPHONENUMBER (
    Z_PK INTEGER PRIMARY KEY,
    ZOWNER INTEGER,
    ZFULLNUMBER TEXT
);
CREATE TABLE ZABCDEMAILADDRESS (
    Z_PK INTEGER PRIMARY KEY,
    ZOWNER INTEGER,
    ZADDRESS TEXT
);
"""


def _seed_address_book(root: Path) -> None:
    source_dir = root / "Sources" / "icloud-test"
    source_dir.mkdir(parents=True)
    db_path = source_dir / "AddressBook-v22.abcddb"
    with closing(sqlite3.connect(db_path)) as db:
        db.executescript(ADDRESS_BOOK_SCHEMA)
        db.execute(
            "INSERT INTO ZABCDRECORD"
            " (Z_PK, ZFIRSTNAME, ZLASTNAME, ZNICKNAME, ZORGANIZATION, ZNAME)"
            " VALUES (1, 'Alice', 'Wonder', 'Ali', '', ''),"
            " (2, 'Bob', 'Builder', '', 'FixIt Co', '')"
        )
        # 10-digit formatted phone in Contacts matches +15551234567 in chat.db
        db.execute(
            "INSERT INTO ZABCDPHONENUMBER (Z_PK, ZOWNER, ZFULLNUMBER)"
            " VALUES (1, 1, '(555) 123-4567'), (2, 2, '+1 (555) 999-9999')"
        )
        db.execute(
            "INSERT INTO ZABCDEMAILADDRESS (Z_PK, ZOWNER, ZADDRESS)"
            " VALUES (1, 1, 'Alice@Example.com')"
        )
        db.commit()


def test_contacts_resolve_names_and_respect_scope() -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        db_path = root / "chat.db"
        ab_dir = root / "AddressBook"
        _seed_sample_db(db_path)
        _seed_address_book(ab_dir)
        scope = {
            "mode": "allowlist",
            "handles": ["+15551234567"],
            "guids": [],
            "group_ids": [],
        }

        status = helper.handle_status(
            {"db_path": str(db_path), "address_book_dir": str(ab_dir)}
        )
        assert status["contacts_readable"] is True

        # Querying chats by nickname resolves Alice's chat and populates display_name.
        chats = helper.handle_chats(
            {
                "db_path": str(db_path),
                "address_book_dir": str(ab_dir),
                "query": "ali",
                "limit": 20,
                "scope": scope,
            }
        )["chats"]
        assert isinstance(chats, list)
        assert len(chats) == 1
        assert chats[0]["display_name"] == "Alice Wonder"
        assert chats[0]["participant_names"] == {"+15551234567": "Alice Wonder"}

        history = helper.handle_read(
            {
                "db_path": str(db_path),
                "address_book_dir": str(ab_dir),
                "handle": "+15551234567",
                "limit": 20,
                "scope": scope,
            }
        )
        msgs = history["messages"]
        assert isinstance(msgs, list)
        assert msgs[0]["sender_name"] == "Alice Wonder"
        assert msgs[1]["sender_name"] == "Alice Wonder"
        assert msgs[2]["sender_name"] is None

        # Allowlist scope exposes only Alice, never Bob.
        scoped_contacts = helper.handle_contacts(
            {
                "address_book_dir": str(ab_dir),
                "limit": 20,
                "scope": {"mode": "allowlist", "handles": ["+15551234567"]},
            }
        )["contacts"]
        assert isinstance(scoped_contacts, list)
        assert [c["name"] for c in scoped_contacts] == ["Alice Wonder"]

        # Open scope finds Bob by organization name.
        open_contacts = helper.handle_contacts(
            {
                "address_book_dir": str(ab_dir),
                "query": "fixit",
                "limit": 20,
                "scope": {"mode": "open", "handles": []},
            }
        )["contacts"]
        assert isinstance(open_contacts, list)
        assert [c["name"] for c in open_contacts] == ["Bob Builder"]
