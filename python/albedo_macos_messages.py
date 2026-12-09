"""One-shot helper for macOS Messages (`chat.db` read + `osascript` send).

The `macos-messages` extension runs this script per RPC with one JSON request
line on stdin and reads one JSON response line from stdout. `chat.db` is always
opened strictly read-only (`?mode=ro` + `PRAGMA query_only = ON`), and sending
passes all message parameters through `osascript` `argv` rather than AppleScript
string interpolation.
"""

import datetime
import json
import os
import sqlite3
import struct
import subprocess
import tempfile
import urllib.parse
from collections.abc import Callable
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path

from albedo_helper_lifetime import Commands, read_request

APPLE_EPOCH_OFFSET = 978_307_200
NS_THRESHOLD = 1_000_000_000_000
NS_PER_SECOND = 1_000_000_000
MAX_MESSAGE_CHARS = 4_000
MAX_PREVIEW_CHARS = 200
MAX_SEARCH_SCAN = 5_000
MAX_CHAT_SCAN = 500
OSASCRIPT_PATH = "/usr/bin/osascript"
OSASCRIPT_TIMEOUT_SECONDS = 12.0
SQLITE_TIMEOUT_SECONDS = 5.0

TAPBACK_NAMES: dict[int, tuple[str, str]] = {
    2000: ("added", "loved"),
    2001: ("added", "liked"),
    2002: ("added", "disliked"),
    2003: ("added", "laughed"),
    2004: ("added", "emphasized"),
    2005: ("added", "questioned"),
    2006: ("added", "emoji"),
    3000: ("removed", "loved"),
    3001: ("removed", "liked"),
    3002: ("removed", "disliked"),
    3003: ("removed", "laughed"),
    3004: ("removed", "emphasized"),
    3005: ("removed", "questioned"),
    3006: ("removed", "emoji"),
}

SEND_CHAT_SCRIPT = """on run argv
  set chatGuid to item 1 of argv
  set messageText to item 2 of argv
  tell application "Messages"
    set targetChat to a reference to chat id chatGuid
    send messageText to targetChat
  end tell
end run"""

SEND_HANDLE_SCRIPT = """on run argv
  set recipientId to item 1 of argv
  set messageText to item 2 of argv
  set servicePref to item 3 of argv
  tell application "Messages"
    set targetAccount to missing value
    repeat with acc in accounts
      try
        if enabled of acc then
          if servicePref is "SMS" and service type of acc = SMS then
            set targetAccount to acc
            exit repeat
          else if servicePref is "RCS" and service type of acc = RCS then
            set targetAccount to acc
            exit repeat
          else if servicePref is "iMessage" and service type of acc = iMessage then
            set targetAccount to acc
            exit repeat
          end if
        end if
      end try
    end repeat
    if targetAccount is missing value then
      error "no enabled " & servicePref & " account in Messages.app" number -1728
    end if
    set targetParticipant to participant recipientId of targetAccount
    send messageText to targetParticipant
  end tell
end run"""

type CommandRunner = Callable[[list[str], float], tuple[int, str, str]]


class MessagesHelperError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


@dataclass(frozen=True, slots=True)
class ScopeFilter:
    mode: str
    handles: frozenset[str]
    guids: frozenset[str]
    group_ids: frozenset[str]


@dataclass(frozen=True, slots=True)
class ChatRow:
    rowid: int
    guid: str
    identifier: str
    display_name: str
    service: str
    is_group: bool


def normalize_handle(raw: str) -> str:
    """Normalize a phone number or email handle for consistent comparison."""
    trimmed = raw.strip()
    if "@" in trimmed:
        return trimmed.lower()
    has_plus = trimmed.startswith("+")
    digits = "".join(ch for ch in trimmed if ch.isdigit())
    if not digits:
        return trimmed.lower()
    return f"+{digits}" if has_plus else digits


def _handles_match(candidate: str, allowed: str) -> bool:
    left = normalize_handle(candidate)
    right = normalize_handle(allowed)
    if left == right:
        return True
    if "@" in left or "@" in right:
        return False
    return left.lstrip("+") == right.lstrip("+")


def _is_group_chat(guid: str, style: int | None) -> bool:
    return ";+;" in guid or style == 43


def _chat_in_scope(chat: ChatRow, scope: ScopeFilter) -> bool:
    if scope.mode == "all":
        return True
    if scope.mode == "direct":
        if not chat.is_group:
            return True
        return chat.guid in scope.guids or chat.identifier in scope.group_ids
    if chat.guid in scope.guids:
        return True
    if chat.is_group:
        return chat.identifier in scope.group_ids
    return any(_handles_match(chat.identifier, handle) for handle in scope.handles)


def _decode_length_prefix(blob: bytes, pos: int) -> tuple[int, int] | None:
    if pos >= len(blob):
        return None
    first = blob[pos]
    if first < 0x80:
        return first, pos + 1
    if first == 0x81 and pos + 3 <= len(blob):
        return int(struct.unpack_from("<H", blob, pos + 1)[0]), pos + 3
    if first == 0x82 and pos + 5 <= len(blob):
        return int(struct.unpack_from("<I", blob, pos + 1)[0]), pos + 5
    if first == 0x83 and pos + 9 <= len(blob):
        return int(struct.unpack_from("<Q", blob, pos + 1)[0]), pos + 9
    return None


def decode_attributed_body(blob: bytes | None) -> str | None:
    """Extract UTF-8 text from an Apple NSArchiver typedstream attributedBody."""
    if not blob:
        return None
    marker = blob.find(b"NSString")
    if marker == -1:
        return None
    tag = blob.find(b"\x01+", marker + len(b"NSString"))
    if tag == -1 or tag - marker > 32:
        return None
    decoded = _decode_length_prefix(blob, tag + 2)
    if decoded is None:
        return None
    length, start = decoded
    end = start + length
    if end > len(blob):
        return None
    text = blob[start:end].decode("utf-8", errors="replace")
    return text if text else None


def resolve_message_text(text: str | None, attributed_body: bytes | None) -> str:
    """Resolve message text from plain `text` or fallback `attributedBody`."""
    raw = text if text else (decode_attributed_body(attributed_body) or "")
    cleaned = raw.replace("\ufffc", "").strip()
    if len(cleaned) <= MAX_MESSAGE_CHARS:
        return cleaned
    return cleaned[:MAX_MESSAGE_CHARS] + " [truncated]"


def apple_date_to_iso(raw: int | None) -> str | None:
    """Convert an Apple CoreData timestamp (ns or s since 2001-01-01) to RFC3339."""
    if raw is None or raw == 0:
        return None
    seconds = raw / NS_PER_SECOND if abs(raw) >= NS_THRESHOLD else float(raw)
    unix_ts = seconds + APPLE_EPOCH_OFFSET
    try:
        dt = datetime.datetime.fromtimestamp(unix_ts, tz=datetime.UTC)
    except OSError, OverflowError, ValueError:
        return None
    return dt.isoformat(timespec="seconds").replace("+00:00", "Z")


def iso_to_apple_date(value: str, *, nanoseconds: bool) -> int:
    """Convert an RFC3339 timestamp to Apple CoreData units."""
    normalized = value.strip()
    if normalized.endswith(("Z", "z")):
        normalized = normalized[:-1] + "+00:00"
    try:
        dt = datetime.datetime.fromisoformat(normalized)
    except ValueError as error:
        raise MessagesHelperError(
            "invalid_timestamp", f"invalid RFC3339 timestamp: {value}"
        ) from error
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.UTC)
    apple_seconds = dt.timestamp() - APPLE_EPOCH_OFFSET
    if nanoseconds:
        return int(apple_seconds * NS_PER_SECOND)
    return int(apple_seconds)


def _detect_nanoseconds(db: sqlite3.Connection) -> bool:
    row = db.execute(
        "SELECT MAX(ABS(date)) FROM message WHERE date IS NOT NULL AND date != 0"
    ).fetchone()
    if row is None or row[0] is None:
        return True
    return int(row[0]) >= NS_THRESHOLD


def _open_readonly(db_path: str) -> sqlite3.Connection:
    path = Path(db_path).expanduser()
    if not path.exists():
        raise MessagesHelperError(
            "db_missing", f"Messages database not found at {path}"
        )
    # Probe with open() rather than os.access(): on macOS, access(2) can report
    # False for TCC-protected paths like ~/Library/Messages/chat.db even when
    # the host app has Full Disk Access and open(2) succeeds.
    try:
        with path.open("rb") as handle:
            handle.read(16)
    except PermissionError as error:
        raise MessagesHelperError(
            "permission_denied",
            f"Cannot read {path}. Grant Full Disk Access to Albedo in "
            "System Settings -> Privacy & Security -> Full Disk Access.",
        ) from error
    except OSError as error:
        raise MessagesHelperError(
            "db_error", f"Failed to read Messages database {path}: {error}"
        ) from error
    uri = "file:" + urllib.parse.quote(str(path), safe="/") + "?mode=ro"
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=SQLITE_TIMEOUT_SECONDS)
        conn.execute("PRAGMA query_only = ON")
        conn.execute("PRAGMA busy_timeout = 5000")
        conn.execute("SELECT 1 FROM chat LIMIT 1").fetchone()
    except sqlite3.OperationalError as error:
        detail = str(error)
        if "unable to open" in detail.lower() or "authorization" in detail.lower():
            raise MessagesHelperError(
                "permission_denied",
                f"Cannot open {path} ({detail}). Grant Full Disk Access to Albedo in "
                "System Settings -> Privacy & Security -> Full Disk Access.",
            ) from error
        raise MessagesHelperError(
            "db_error", f"Failed to read Messages database {path}: {detail}"
        ) from error
    return conn


def _parse_scope(raw: object) -> ScopeFilter:
    if not isinstance(raw, dict):
        return ScopeFilter("allowlist", frozenset(), frozenset(), frozenset())
    mode = str(raw.get("mode", "allowlist"))
    handles = frozenset(
        str(item) for item in _list_of_strings(raw.get("handles")) if item
    )
    guids = frozenset(str(item) for item in _list_of_strings(raw.get("guids")) if item)
    group_ids = frozenset(
        str(item) for item in _list_of_strings(raw.get("group_ids")) if item
    )
    return ScopeFilter(mode=mode, handles=handles, guids=guids, group_ids=group_ids)


def _list_of_strings(value: object) -> list[str]:
    if not isinstance(value, list):
        return []
    return [item for item in value if isinstance(item, str)]


def _str_or_none(value: object) -> str | None:
    if isinstance(value, str) and value != "":
        return value
    return None


def _chat_participants(db: sqlite3.Connection, chat_rowid: int) -> list[str]:
    rows = db.execute(
        """
        SELECT h.id
        FROM handle h
        JOIN chat_handle_join chj ON chj.handle_id = h.ROWID
        WHERE chj.chat_id = ?
        ORDER BY h.ROWID ASC
        """,
        (chat_rowid,),
    ).fetchall()
    return [str(row[0]) for row in rows if row[0]]


def _latest_message(
    db: sqlite3.Connection, chat_rowid: int
) -> tuple[str | None, str | None]:
    row = db.execute(
        """
        SELECT m.date, m.text, m.attributedBody
        FROM chat_message_join cmj
        JOIN message m ON m.ROWID = cmj.message_id
        WHERE cmj.chat_id = ? AND COALESCE(m.item_type, 0) = 0
        ORDER BY cmj.message_date DESC, cmj.message_id DESC
        LIMIT 1
        """,
        (chat_rowid,),
    ).fetchone()
    if row is None:
        return None, None
    timestamp = apple_date_to_iso(row[0])
    body = resolve_message_text(row[1], row[2])
    if len(body) > MAX_PREVIEW_CHARS:
        body = body[:MAX_PREVIEW_CHARS] + "..."
    return timestamp, body or None


def _chat_matches_query(chat: ChatRow, participants: list[str], needle: str) -> bool:
    if not needle:
        return True
    haystacks = [chat.guid, chat.identifier, chat.display_name, *participants]
    return any(needle in item.lower() for item in haystacks)


def _load_chats(db: sqlite3.Connection) -> list[ChatRow]:
    rows = db.execute(
        """
        SELECT c.ROWID, c.guid, c.chat_identifier, COALESCE(c.display_name, ''),
               COALESCE(c.service_name, ''), c.style
        FROM chat c
        LEFT JOIN (
            SELECT chat_id, MAX(message_date) AS last_date
            FROM chat_message_join
            GROUP BY chat_id
        ) latest ON latest.chat_id = c.ROWID
        ORDER BY COALESCE(latest.last_date, 0) DESC, c.ROWID DESC
        LIMIT ?
        """,
        (MAX_CHAT_SCAN,),
    ).fetchall()
    return [
        ChatRow(
            rowid=int(row[0]),
            guid=str(row[1] or ""),
            identifier=str(row[2] or ""),
            display_name=str(row[3] or ""),
            service=str(row[4] or ""),
            is_group=_is_group_chat(str(row[1] or ""), row[5]),
        )
        for row in rows
    ]


def handle_status(request: dict[str, object]) -> dict[str, object]:
    db_path = str(request.get("db_path", ""))
    osascript_ok = os.access(OSASCRIPT_PATH, os.X_OK)
    db_readable = False
    db_error: str | None = None
    try:
        with closing(_open_readonly(db_path)):
            db_readable = True
    except MessagesHelperError as error:
        db_error = error.message
    return {
        "db_path": str(Path(db_path).expanduser()),
        "db_readable": db_readable,
        "db_error": db_error,
        "osascript_available": osascript_ok,
    }


def handle_chats(request: dict[str, object]) -> dict[str, object]:
    db_path = str(request.get("db_path", ""))
    limit = max(1, int(str(request.get("limit", 20))))
    scope = _parse_scope(request.get("scope"))
    needle = (_str_or_none(request.get("query")) or "").lower()
    results: list[dict[str, object]] = []
    with closing(_open_readonly(db_path)) as db:
        for chat in _load_chats(db):
            if not _chat_in_scope(chat, scope):
                continue
            participants = _chat_participants(db, chat.rowid)
            if not _chat_matches_query(chat, participants, needle):
                continue
            last_at, preview = _latest_message(db, chat.rowid)
            results.append(
                {
                    "guid": chat.guid,
                    "identifier": chat.identifier,
                    "display_name": chat.display_name,
                    "service": chat.service,
                    "is_group": chat.is_group,
                    "participants": participants,
                    "last_message_at": last_at,
                    "last_message_preview": preview,
                }
            )
            if len(results) >= limit:
                break
    return {"chats": results}


def _chat_matches_target(
    chat: ChatRow,
    *,
    chat_guid: str | None,
    handle: str | None,
    group_id: str | None,
) -> bool:
    if chat_guid is not None:
        return chat.guid == chat_guid
    if group_id is not None:
        return chat.is_group and chat.identifier == group_id
    if handle is not None:
        return not chat.is_group and _handles_match(chat.identifier, handle)
    return False


def _find_matching_chats(
    db: sqlite3.Connection,
    *,
    chat_guid: str | None,
    handle: str | None,
    group_id: str | None,
    scope: ScopeFilter,
) -> list[ChatRow]:
    return [
        chat
        for chat in _load_chats(db)
        if _chat_in_scope(chat, scope)
        and _chat_matches_target(
            chat, chat_guid=chat_guid, handle=handle, group_id=group_id
        )
    ]


def _message_attachments(
    db: sqlite3.Connection, message_rowid: int
) -> list[dict[str, object]]:
    rows = db.execute(
        """
        SELECT COALESCE(a.transfer_name, ''), COALESCE(a.filename, ''),
               COALESCE(a.mime_type, ''), COALESCE(a.total_bytes, 0)
        FROM attachment a
        JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
        WHERE maj.message_id = ?
        ORDER BY a.ROWID ASC
        """,
        (message_rowid,),
    ).fetchall()
    attachments: list[dict[str, object]] = []
    for transfer_name, filename, mime_type, total_bytes in rows:
        name = str(transfer_name) or (Path(str(filename)).name if filename else "")
        attachments.append(
            {
                "name": name,
                "mime_type": str(mime_type),
                "bytes": int(total_bytes),
            }
        )
    return attachments


def _format_message_row(
    db: sqlite3.Connection,
    row: tuple[object, ...],
    chat: ChatRow,
) -> dict[str, object]:
    rowid = int(str(row[0]))
    guid = str(row[1] or "")
    text = resolve_message_text(
        row[2] if isinstance(row[2], str) else None,
        row[3] if isinstance(row[3], bytes) else None,
    )
    is_from_me = bool(row[4])
    sender = "me" if is_from_me else str(row[5] or chat.identifier)
    timestamp = apple_date_to_iso(row[6] if isinstance(row[6], int) else None)
    assoc_type = int(str(row[7] or 0))
    assoc_guid = _str_or_none(row[8])
    thread_guid = _str_or_none(row[9])
    has_attachments = bool(row[10])
    reaction = TAPBACK_NAMES.get(assoc_type)
    entry: dict[str, object] = {
        "guid": guid,
        "chat_guid": chat.guid,
        "sender": sender,
        "is_from_me": is_from_me,
        "timestamp": timestamp,
        "text": text,
        "attachments": _message_attachments(db, rowid) if has_attachments else [],
    }
    if reaction is not None:
        entry["reaction"] = {
            "action": reaction[0],
            "kind": reaction[1],
            "target_guid": assoc_guid,
        }
    if thread_guid is not None:
        entry["reply_to_guid"] = thread_guid
    return entry


READ_MESSAGES_SQL = """
SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.is_from_me,
       h.id, m.date, m.associated_message_type, m.associated_message_guid,
       m.thread_originator_guid, m.cache_has_attachments, cmj.chat_id
FROM message m
JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
LEFT JOIN handle h ON h.ROWID = m.handle_id
WHERE cmj.chat_id IN (SELECT value FROM json_each(?))
  AND COALESCE(m.item_type, 0) = 0
  AND (? IS NULL OR m.date < ?)
  AND (? IS NULL OR m.date > ?)
ORDER BY m.date DESC, m.ROWID DESC
LIMIT ?
"""

SEARCH_MESSAGES_SQL = """
SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.is_from_me,
       h.id, m.date, m.associated_message_type, m.associated_message_guid,
       m.thread_originator_guid, m.cache_has_attachments, cmj.chat_id
FROM message m
JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
LEFT JOIN handle h ON h.ROWID = m.handle_id
WHERE cmj.chat_id IN (SELECT value FROM json_each(?))
  AND COALESCE(m.item_type, 0) = 0
  AND COALESCE(m.associated_message_type, 0) = 0
ORDER BY m.date DESC, m.ROWID DESC
LIMIT ?
"""


def _parse_time_bounds(
    db: sqlite3.Connection,
    before_iso: str | None,
    after_iso: str | None,
) -> tuple[int | None, int | None]:
    nanoseconds = _detect_nanoseconds(db)
    before_val = (
        iso_to_apple_date(before_iso, nanoseconds=nanoseconds)
        if before_iso is not None
        else None
    )
    after_val = (
        iso_to_apple_date(after_iso, nanoseconds=nanoseconds)
        if after_iso is not None
        else None
    )
    return before_val, after_val


def handle_read(request: dict[str, object]) -> dict[str, object]:
    db_path = str(request.get("db_path", ""))
    limit = max(1, int(str(request.get("limit", 20))))
    scope = _parse_scope(request.get("scope"))
    with closing(_open_readonly(db_path)) as db:
        chats = _find_matching_chats(
            db,
            chat_guid=_str_or_none(request.get("chat_guid")),
            handle=_str_or_none(request.get("handle")),
            group_id=_str_or_none(request.get("group_id")),
            scope=scope,
        )
        if not chats:
            raise MessagesHelperError(
                "chat_not_found", "no matching in-scope chat found"
            )
        before_val, after_val = _parse_time_bounds(
            db,
            _str_or_none(request.get("before")),
            _str_or_none(request.get("after")),
        )
        chat_by_id = {chat.rowid: chat for chat in chats}
        rows = db.execute(
            READ_MESSAGES_SQL,
            (
                json.dumps([chat.rowid for chat in chats]),
                before_val,
                before_val,
                after_val,
                after_val,
                limit,
            ),
        ).fetchall()
        primary = chats[0]
        messages = [
            _format_message_row(db, row, chat_by_id[int(row[11])])
            for row in reversed(rows)
        ]
        return {
            "chat": {
                "guid": primary.guid,
                "identifier": primary.identifier,
                "display_name": primary.display_name,
                "service": primary.service,
                "is_group": primary.is_group,
                "participants": _chat_participants(db, primary.rowid),
            },
            "messages": messages,
        }


def handle_search(request: dict[str, object]) -> dict[str, object]:
    db_path = str(request.get("db_path", ""))
    query = (_str_or_none(request.get("query")) or "").lower()
    if not query:
        raise MessagesHelperError("invalid_query", "search query must be nonempty")
    limit = max(1, int(str(request.get("limit", 20))))
    scope = _parse_scope(request.get("scope"))
    chat_guid = _str_or_none(request.get("chat_guid"))
    handle = _str_or_none(request.get("handle"))
    group_id = _str_or_none(request.get("group_id"))

    with closing(_open_readonly(db_path)) as db:
        if any(value is not None for value in (chat_guid, handle, group_id)):
            chats = _find_matching_chats(
                db, chat_guid=chat_guid, handle=handle, group_id=group_id, scope=scope
            )
        else:
            chats = [chat for chat in _load_chats(db) if _chat_in_scope(chat, scope)]
        if not chats:
            return {"matches": []}
        chat_by_id = {chat.rowid: chat for chat in chats}
        chat_ids_json = json.dumps([chat.rowid for chat in chats])
        matches: list[dict[str, object]] = []
        for row in db.execute(SEARCH_MESSAGES_SQL, (chat_ids_json, MAX_SEARCH_SCAN)):
            body = resolve_message_text(
                row[2] if isinstance(row[2], str) else None,
                row[3] if isinstance(row[3], bytes) else None,
            )
            if query in body.lower():
                matches.append(_format_message_row(db, row, chat_by_id[int(row[11])]))
                if len(matches) >= limit:
                    break
        return {"matches": matches}


def build_send_argv(
    *, target_kind: str, target: str, text: str, service: str | None
) -> list[str]:
    """Construct the argv for `/usr/bin/osascript` with zero string interpolation."""
    if target_kind == "chat":
        return [OSASCRIPT_PATH, "-e", SEND_CHAT_SCRIPT, "--", target, text]
    chosen_service = service if service in ("iMessage", "SMS", "RCS") else "iMessage"
    return [
        OSASCRIPT_PATH,
        "-e",
        SEND_HANDLE_SCRIPT,
        "--",
        target,
        text,
        chosen_service,
    ]


def _run_command_with_lifetime(
    commands: Commands, argv: list[str], timeout: float
) -> tuple[int, str, str]:
    with (
        tempfile.TemporaryFile() as out,
        tempfile.TemporaryFile() as err,
        Path(os.devnull).open("rb") as devnull,
    ):
        process = commands.start(argv, cwd=None, stdin=devnull, stdout=out, stderr=err)
        try:
            commands.wait(process, timeout)
        except subprocess.TimeoutExpired:
            raise MessagesHelperError(
                "send_timeout",
                "Messages.app did not finish sending before the timeout; "
                "inspect Messages before retrying.",
            ) from None
        finally:
            commands.finish(process)
        out.seek(0)
        err.seek(0)
        stdout = out.read(65_536).decode("utf-8", errors="replace").strip()
        stderr = err.read(65_536).decode("utf-8", errors="replace").strip()
        return process.returncode or 0, stdout, stderr


def _translate_osascript_error(status: int, stderr: str) -> MessagesHelperError:
    lower = stderr.lower()
    if "-1743" in stderr or "not authorized to send apple events" in lower:
        return MessagesHelperError(
            "automation_denied",
            "macOS denied Automation access to Messages.app. Enable it in "
            "System Settings -> Privacy & Security -> Automation.",
        )
    if "no enabled " in lower and "account in messages.app" in lower:
        return MessagesHelperError(
            "account_unavailable",
            f"Messages.app has no enabled account for that service ({stderr}).",
        )
    if (
        "-1728" in stderr
        or "can't get chat" in lower
        or "can't get participant" in lower
    ):
        return MessagesHelperError(
            "target_not_found",
            f"Messages.app could not find that chat or recipient ({stderr}).",
        )
    detail = stderr or f"osascript exited with status {status}"
    return MessagesHelperError("send_failed", f"Messages.app send failed: {detail}")


def handle_send(request: dict[str, object], runner: CommandRunner) -> dict[str, object]:
    target_kind = str(request.get("target_kind", ""))
    target = str(request.get("target", ""))
    text = str(request.get("text", ""))
    service = _str_or_none(request.get("service"))
    if target_kind not in ("chat", "handle") or not target or not text.strip():
        raise MessagesHelperError("invalid_send", "send requires a target and text")
    argv = build_send_argv(
        target_kind=target_kind, target=target, text=text, service=service
    )
    status, _, stderr = runner(argv, OSASCRIPT_TIMEOUT_SECONDS)
    if status != 0:
        raise _translate_osascript_error(status, stderr)
    return {
        "sent": True,
        "target_kind": target_kind,
        "target": target,
        "service": service or ("chat" if target_kind == "chat" else "iMessage"),
    }


def dispatch(request: dict[str, object], runner: CommandRunner) -> dict[str, object]:
    op = request.get("op")
    if op == "status":
        return handle_status(request)
    if op == "chats":
        return handle_chats(request)
    if op == "read":
        return handle_read(request)
    if op == "search":
        return handle_search(request)
    if op == "send":
        return handle_send(request, runner)
    raise MessagesHelperError("unknown_op", f"unknown operation: {op}")


def main() -> int:
    raw = read_request()
    commands = Commands()

    def run_osascript(argv: list[str], timeout: float) -> tuple[int, str, str]:
        return _run_command_with_lifetime(commands, argv, timeout)

    try:
        payload = json.loads(raw.decode("utf-8"))
        if not isinstance(payload, dict):
            raise MessagesHelperError(
                "invalid_request", "request must be a JSON object"
            )
        data = dispatch(payload, run_osascript)
        response: dict[str, object] = {"ok": True, "data": data}
    except MessagesHelperError as error:
        response = {"ok": False, "code": error.code, "message": error.message}
    except (json.JSONDecodeError, UnicodeDecodeError) as error:
        response = {
            "ok": False,
            "code": "invalid_request",
            "message": f"invalid request JSON: {error}",
        }
    print(json.dumps(response, ensure_ascii=False), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
