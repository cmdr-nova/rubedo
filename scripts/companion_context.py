"""Trusted caller boundary for companion history and owner-approved summaries."""

import hashlib
import json
import os
import re
import stat
import tempfile
from dataclasses import asdict, dataclass
from datetime import date, timedelta
from pathlib import Path
from typing import Literal

from federated_activity import Friend

_SLUG = re.compile(r"[a-z][a-z0-9_-]{0,31}")
_MAX_APPROVALS = 64
_MAX_SUMMARY = 240
_MAX_RECORD_BYTES = 2048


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
