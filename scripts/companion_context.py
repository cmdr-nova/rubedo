"""Trusted caller boundary for companion history and owner-approved summaries."""

import hashlib
import hmac
import json
import os
import re
import sqlite3
import stat
import sys
import tempfile
from contextlib import closing
from dataclasses import asdict, dataclass
from datetime import date, timedelta
from pathlib import Path
from threading import Lock
from typing import Literal

from federated_activity import Friend, project, render

_SLUG = re.compile(r"[a-z][a-z0-9_-]{0,31}")
_MAX_APPROVALS = 64
_MAX_SUMMARY = 240
_MAX_RECORD_BYTES = 2048
_CONTEXT_ERRORS = (OSError, ValueError, TypeError, sqlite3.Error)
_PATH_ERRORS = (OSError, ValueError)


@dataclass(frozen=True)
class ContextScope:
    """Identity of a lane and actual provider from trusted routing configuration."""

    audience: Literal["owner-local", "owner-remote", "public"]
    lane: str
    provider: str
    text_only: bool

    def __post_init__(self) -> None:
        """Refuse ambiguous names rather than reuse an unclassified history."""
        if self.audience not in {"owner-local", "owner-remote", "public"}:
            raise ValueError("invalid conversation audience")
        if not _SLUG.fullmatch(self.lane) or not _SLUG.fullmatch(self.provider):
            raise ValueError("invalid conversation scope")


@dataclass(frozen=True)
class HistoryPaths:
    """Dedicated history and state files for precisely one trusted scope."""

    history: Path
    state: Path


def history_paths(directory: Path, scope: ContextScope) -> HistoryPaths:
    """Never fall back to shared or unclassified history across providers."""
    # The separators cannot occur in any of the individual validated slugs.
    mode = "text" if scope.text_only else "tools"
    key = f"{scope.audience}.{scope.lane}.{scope.provider}.{mode}"
    return HistoryPaths(directory / f"{key}.history", directory / f"{key}.state")


@dataclass(frozen=True)
class ApprovedSummary:
    """One owner-authored approval, bound to an exact conversation scope."""

    target: str
    kind: Literal["peer", "guest"]
    identity: str
    topic: str | None
    approved_on: str
    summary: str

    def __post_init__(self) -> None:
        """Only bounded, printable, single-line owner text is accepted."""
        if not _SLUG.fullmatch(self.target) or not self.identity:
            raise ValueError("invalid approval identity")
        if self.kind == "guest" and not self.topic:
            raise ValueError("guest approval requires an exact topic")
        if self.kind == "peer" and self.topic is not None:
            raise ValueError("private peer approval cannot carry a guest topic")
        if self.kind not in {"peer", "guest"}:
            raise ValueError("invalid approval kind")
        if any(len(item or "") > 160 for item in (self.identity, self.topic)):
            raise ValueError("approval scope is too long")
        if date.fromisoformat(self.approved_on).isoformat() != self.approved_on:
            raise ValueError("invalid approval date")
        if not 1 <= len(self.summary) <= _MAX_SUMMARY or not self.summary.isprintable():
            raise ValueError("invalid approval text")


def _owner_directory(directory: Path) -> None:
    metadata = directory.lstat()
    if (
        not stat.S_ISDIR(metadata.st_mode)
        or metadata.st_uid != os.geteuid()
        or stat.S_IMODE(metadata.st_mode) != 0o700
    ):
        raise PermissionError("approval directory must be private to its owner")


def _record(approval: ApprovedSummary) -> bytes:
    return json.dumps(asdict(approval), ensure_ascii=True, sort_keys=True).encode(
        "ascii"
    )


def _id(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def approve(directory: Path, approval: ApprovedSummary) -> str:
    """Persist one explicit owner decision atomically; never call a model."""
    _owner_directory(directory)
    data = _record(approval)
    if len(data) > _MAX_RECORD_BYTES:
        raise ValueError("approval record is too large")
    identity = _id(data)
    path = directory / f"{identity}.json"
    if path.exists():
        if _read(path) != approval:
            raise ValueError("approval identity conflict")
        return identity
    if len(list(directory.glob("*.json"))) >= _MAX_APPROVALS:
        raise ValueError("approval store needs owner maintenance")
    # Private temporary file first, then the complete immutable record. A
    # repeated concurrent approval can only replace it with identical bytes.
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as handle:
        temporary = Path(handle.name)
        try:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
            temporary.replace(path)
            descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(descriptor)
            finally:
                os.close(descriptor)
        finally:
            temporary.unlink(missing_ok=True)
    return identity


def _read(path: Path) -> ApprovedSummary:
    metadata = path.lstat()
    if (
        not stat.S_ISREG(metadata.st_mode)
        or metadata.st_uid != os.geteuid()
        or stat.S_IMODE(metadata.st_mode) != 0o600
        or metadata.st_size > _MAX_RECORD_BYTES
    ):
        raise PermissionError("invalid private approval file")
    data = path.read_bytes()
    if path.name != f"{_id(data)}.json":
        raise ValueError("approval bytes do not match their identity")
    return ApprovedSummary(**json.loads(data))


def private_summaries(
    directory: Path,
    friends: tuple[Friend, ...],
    *,
    target: str,
    today: date,
    scope: ContextScope,
) -> tuple[str, ...]:
    """Only owner-local text-only turns see currently authorized summaries."""
    if scope.audience != "owner-local" or not scope.text_only:
        return ()
    _owner_directory(directory)
    paths = sorted(directory.glob("*.json"))
    if len(paths) > _MAX_APPROVALS or len(friends) > 8:
        raise ValueError("approval scope exceeds its bound")
    selected = {
        (friend.kind, friend.identity, friend.topic): friend for friend in friends
    }
    eligible: list[tuple[date, str]] = []
    for path in paths:
        item = _read(path)
        friend = selected.get((item.kind, item.identity, item.topic))
        if item.target != target or friend is None:
            continue
        approved_on = date.fromisoformat(item.approved_on)
        days = 30 if item.kind == "guest" else 90
        if not today - timedelta(days=days - 1) <= approved_on <= today:
            continue
        # The label is local owner configuration, not guest-provided text.
        if not re.fullmatch(r"[A-Za-z][A-Za-z0-9 _-]{0,31}", friend.label):
            raise ValueError("invalid owner label")
        eligible.append((approved_on, f"{friend.label}: {item.summary}"))
    return tuple(text for _, text in sorted(eligible, reverse=True)[:8])


def private_activity(
    activity: str,
    scope: ContextScope,
) -> str:
    """Never attach the private federation projection to remote or public turns."""
    if scope.audience != "owner-local" or not scope.text_only:
        return ""
    return activity[:2048]


def owner_scope(
    *,
    authenticated: bool,
    private: bool,
    lane: str,
    provider: str,
    text_only: bool,
) -> ContextScope | None:
    """Classify an actual turn, using only trusted caller and routing metadata.

    Unauthenticated or public callers keep their existing per-person storage.
    Unknown providers are never treated as an owner-local provider.
    """
    if not authenticated or not private:
        return None
    audience: Literal["owner-local", "owner-remote"] = (
        "owner-local" if provider in {"grid-ollama", "mac-ollama"} else "owner-remote"
    )
    return ContextScope(audience, lane, provider, text_only)


def scoped_owner_paths(directory: Path, scope: ContextScope) -> HistoryPaths:
    """Only use a private owner directory, never legacy context or state files."""
    if scope.audience == "public":
        raise ValueError("public history belongs to the existing per-person adapter")
    directory.mkdir(mode=0o700, exist_ok=True)
    _owner_directory(directory)
    paths = history_paths(directory, scope)
    for path in (paths.history, paths.state):
        try:
            metadata = path.lstat()
        except FileNotFoundError:
            continue
        if (
            not stat.S_ISREG(metadata.st_mode)
            or metadata.st_uid != os.geteuid()
            or stat.S_IMODE(metadata.st_mode) != 0o600
        ):
            raise PermissionError("invalid owner history file")
    return paths


def active_guest_friends(
    directory: Path,
    friends: tuple[Friend, ...],
    *,
    now: int,
) -> tuple[Friend, ...]:
    """Read exact active guest leases from the authoritative gate, never its text."""
    if len(friends) > 8:
        raise ValueError("too many approved friend scopes")
    with closing(
        sqlite3.connect(
            directory.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.2
        )
    ) as connection:
        return tuple(
            friend
            for friend in friends
            if friend.kind == "guest"
            and friend.topic is not None
            and re.fullmatch(r"[a-f0-9]{64}", friend.identity)
            and connection.execute(
                "SELECT 1 FROM peers WHERE id = ? AND topic = ? "
                "AND status = 'approved' AND expires > ?",
                (friend.identity, friend.topic, now),
            ).fetchone()
            is not None
        )


def owner_prompt(
    scope: ContextScope,
    friends: tuple[Friend, ...],
    *,
    target: str,
    today: date,
    peer_ledger: Path,
    guest_ledger: Path,
    approvals: Path,
) -> str:
    """Assemble owner-only metadata and individually approved summaries.

    The trusted caller must check exact current peer permission or guest leases
    before supplying friends, and scope the resulting reply as private data.
    Never log this projection or its resulting reply to shared memory.
    """
    if scope.audience != "owner-local" or not scope.text_only or not friends:
        return ""
    try:
        facts = render(
            project(
                friends,
                agent=target,
                today=today,
                peer_ledger=peer_ledger,
                guest_ledger=guest_ledger,
            )
        )
        summaries = private_summaries(
            approvals, friends, target=target, today=today, scope=scope
        )
    except _CONTEXT_ERRORS:
        return ""
    # No raw guest or peer transcript enters this prompt.
    return "\n".join(part for part in (facts, *summaries) if part)


class AvatarRequestVerifier:
    """Authenticate the trusted local avatar adapter; never trust a supplied UUID."""

    def __init__(self, key: bytes) -> None:
        if len(key) != 32:
            raise ValueError("invalid avatar authentication key")
        self._key = key
        self._seen: dict[str, int] = {}
        self._lock = Lock()

    def verify(
        self, body: bytes, timestamp: str, nonce: str, signature: str, *, now: int
    ) -> bool:
        """Validate the exact body, clock window and unique nonce before owner use."""
        if (
            len(body) > 131_072
            or not re.fullmatch(r"[0-9]{1,12}", timestamp)
            or not re.fullmatch(r"[0-9a-f]{32}", nonce)
            or not re.fullmatch(r"[0-9a-f]{64}", signature)
        ):
            return False
        issued = int(timestamp)
        if abs(now - issued) > 30:
            return False
        message = (
            b"rubedo-owner-grid-v1\n"
            + timestamp.encode()
            + b"\n"
            + nonce.encode()
            + b"\n"
            + body
        )
        expected = hmac.digest(self._key, message, "sha256").hex()
        if not hmac.compare_digest(expected, signature):
            return False
        with self._lock:
            self._seen = {
                key: expiry for key, expiry in self._seen.items() if expiry >= now
            }
            if nonce in self._seen or len(self._seen) >= 256:
                return False
            self._seen[nonce] = issued + 30
        return True


def read_peer_snapshot(path: Path, *, now: int, trusted_uid: int = 0) -> str:
    """Read bounded, short-lived metadata from the trusted exporter, not its ledger."""
    try:
        meta = path.lstat()
        if (
            not stat.S_ISREG(meta.st_mode)
            or meta.st_uid != trusted_uid
            or stat.S_IMODE(meta.st_mode) != 0o640
            or meta.st_size > 4096
        ):
            return ""
        data = json.loads(path.read_bytes())
        if type(data) is not dict or set(data) != {"issued", "context"}:
            return ""
        if (
            type(data["issued"]) is not int
            or not 0 <= now - data["issued"] <= 90
            or type(data["context"]) is not str
            or len(data["context"]) > 640
        ):
            return ""
        return data["context"]
    except _CONTEXT_ERRORS:
        return ""


def _main(args: list[str]) -> int:
    """Narrow shell adapter; caller owns authentication and actual provider routing."""
    if len(args) != 5 or args[0] != "paths" or args[4] not in {"text", "tools"}:
        return 2
    scope = owner_scope(
        authenticated=True,
        private=True,
        lane=args[2],
        provider=args[3],
        text_only=args[4] == "text",
    )
    assert scope is not None
    try:
        paths = scoped_owner_paths(Path(args[1]), scope)
    except _PATH_ERRORS:
        return 1
    print(paths.history)
    print(paths.state)
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
