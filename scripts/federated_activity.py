"""Read-only, owner-scoped activity from companion federation ledgers."""

import re
import sqlite3
from contextlib import closing
from dataclasses import dataclass
from datetime import date, timedelta
from pathlib import Path
from typing import Literal

_LABEL = re.compile(r"[A-Za-z][A-Za-z0-9 _-]{0,31}")
_MAX_FRIENDS = 8

# External federation ledgers, not the Rubedo session database. Select only
# confirmed activity metadata; never select guest, reply, text, or topic text.
_PEER_QUERY = """
SELECT COUNT(*), MAX(day) FROM (
    SELECT day FROM turns
    WHERE peer = ? AND day BETWEEN ? AND ?
    GROUP BY day
    HAVING SUM(direction = 'in' AND state = 'received') > 0
       AND SUM(direction = 'out' AND state = 'sent') > 0
)
"""
_GUEST_QUERY = """
SELECT COUNT(DISTINCT date(remembered, 'unixepoch')),
       MAX(date(remembered, 'unixepoch'))
FROM friendship_memory
WHERE peer = ? AND target = ? AND topic = ?
  AND date(remembered, 'unixepoch') BETWEEN ? AND ?
"""


@dataclass(frozen=True)
class Friend:
    """An exact identity and display label supplied by the trusted owner."""

    kind: Literal["peer", "guest"]
    identity: str
    label: str
    topic: str | None = None


@dataclass(frozen=True)
class Activity:
    """A bounded projection of confirmed conversation days."""

    label: str
    days: int
    latest: date


def _read(path: Path, query: str, params: tuple[str, ...]) -> tuple[int, str | None]:
    with closing(
        sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.2)
    ) as connection:
        row = connection.execute(query, params).fetchone()
    if row is None:
        raise ValueError("activity query returned no result")
    count, latest = row
    if not isinstance(count, int) or count < 0:
        raise ValueError("invalid activity count")
    if latest is not None and not isinstance(latest, str):
        raise ValueError("invalid activity date")
    return count, latest


def _activity(
    friend: Friend,
    *,
    agent: str,
    today: date,
    peer_ledger: Path,
    guest_ledger: Path,
) -> Activity | None:
    if not _LABEL.fullmatch(friend.label) or not friend.identity:
        raise ValueError("invalid owner friend mapping")
    if friend.kind == "peer" and friend.topic is None:
        start = today - timedelta(days=89)
        count, latest = _read(
            peer_ledger,
            _PEER_QUERY,
            (friend.identity, start.isoformat(), today.isoformat()),
        )
    elif friend.kind == "guest" and friend.topic:
        start = today - timedelta(days=29)
        count, latest = _read(
            guest_ledger,
            _GUEST_QUERY,
            (
                friend.identity,
                agent,
                friend.topic,
                start.isoformat(),
                today.isoformat(),
            ),
        )
    else:
        raise ValueError("invalid federation scope")
    if count == 0 and latest is None:
        return None
    if latest is None or not 1 <= count <= (today - start).days + 1:
        raise ValueError("invalid activity aggregate")
    last = date.fromisoformat(latest)
    if not start <= last <= today:
        raise ValueError("activity date outside requested window")
    return Activity(friend.label, count, last)


def project(
    friends: tuple[Friend, ...],
    *,
    agent: str,
    today: date,
    peer_ledger: Path,
    guest_ledger: Path,
) -> tuple[Activity, ...]:
    """Read only locally owner-selected identities from the existing durable ledgers."""
    if not _LABEL.fullmatch(agent) or len(friends) > _MAX_FRIENDS:
        raise ValueError("invalid activity projection scope")
    if len({friend.label.casefold() for friend in friends}) != len(friends):
        raise ValueError("duplicate owner friend label")
    if len({(friend.kind, friend.identity, friend.topic) for friend in friends}) != len(
        friends
    ):
        raise ValueError("duplicate owner friend scope")
    activities = (
        _activity(
            friend,
            agent=agent,
            today=today,
            peer_ledger=peer_ledger,
            guest_ledger=guest_ledger,
        )
        for friend in friends
    )
    return tuple(item for item in activities if item is not None)


def render(activities: tuple[Activity, ...]) -> str:
    """Render data for an authenticated owner conversation, never a public lane."""
    if len(activities) > _MAX_FRIENDS or any(
        not _LABEL.fullmatch(item.label) or not 1 <= item.days <= 90
        for item in activities
    ):
        raise ValueError("invalid activity projection")
    return "\n".join(
        f"{item.label}: confirmed conversation on {item.days} day(s); "
        f"most recent {item.latest.isoformat()}."
        for item in activities
    )
