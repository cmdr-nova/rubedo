"""Provider history and approved memories must not cross trust boundaries."""

import ast
import hmac
import json
import os
import sqlite3
from contextlib import closing
from datetime import date
from pathlib import Path

import companion_context
import federated_activity
import pytest
from companion_context import (
    ApprovedSummary,
    AvatarRequestVerifier,
    ContextScope,
    active_guest_friends,
    approve,
    history_paths,
    owner_prompt,
    owner_scope,
    private_activity,
    private_summaries,
    read_peer_snapshot,
    scoped_owner_paths,
)
from federated_activity import Friend


def test_each_provider_and_audience_has_distinct_history(tmp_path: Path) -> None:
    scopes = (
        ContextScope("owner-local", "telegram", "ollama", True),
        ContextScope("owner-remote", "telegram", "cloud", True),
        ContextScope("owner-remote", "telegram", "other", True),
        ContextScope("public", "telegram", "ollama", True),
    )
    paths = tuple(history_paths(tmp_path, scope) for scope in scopes)
    assert len({path.history for path in paths}) == len(scopes)
    assert len({path.state for path in paths}) == len(scopes)
    paths[0].history.write_text("PRIVATE")
    assert all(not path.history.exists() for path in paths[1:])
    assert private_activity("PRIVATE", scopes[0]) == "PRIVATE"
    for scope in scopes[1:]:
        assert private_activity("PRIVATE", scope) == ""
    assert (
        private_activity(
            "PRIVATE", ContextScope("owner-local", "telegram", "ollama", False)
        )
        == ""
    )


def test_approved_summaries_are_durable_exact_scope_and_owner_local(
    tmp_path: Path,
) -> None:
    directory = tmp_path / "approved"
    directory.mkdir(mode=0o700)
    approved = ApprovedSummary(
        "agent", "guest", "fingerprint", "talk", "2026-12-23", "Discussed pixel art."
    )
    assert approve(directory, approved) == approve(directory, approved)
    assert len(list(directory.glob("*.json"))) == 1
    local = ContextScope("owner-local", "telegram", "ollama", True)
    guest = Friend("guest", "fingerprint", "Friend", "talk")

    def read(
        scope: ContextScope, friends: tuple[Friend, ...], target: str, today: date
    ) -> tuple[str, ...]:
        return private_summaries(
            directory, friends, target=target, today=today, scope=scope
        )

    today = date(2026, 12, 23)
    assert read(local, (guest,), "agent", today) == ("Friend: Discussed pixel art.",)
    assert read(local, (guest,), "other", today) == ()
    assert read(local, (), "agent", today) == ()
    assert (
        read(
            local, (Friend("guest", "fingerprint", "Friend", "other"),), "agent", today
        )
        == ()
    )
    assert read(local, (guest,), "agent", date(2027, 2, 1)) == ()
    assert (
        read(
            ContextScope("owner-remote", "telegram", "cloud", True),
            (guest,),
            "agent",
            today,
        )
        == ()
    )
    assert (
        read(
            ContextScope("public", "telegram", "ollama", True), (guest,), "agent", today
        )
        == ()
    )
    assert (
        read(
            ContextScope("owner-local", "telegram", "ollama", False),
            (guest,),
            "agent",
            today,
        )
        == ()
    )
    # Corrupted content is refused rather than becoming approved prompt data.
    path = next(directory.glob("*.json"))
    path.write_text("tampered")
    with pytest.raises(ValueError):
        read(local, (guest,), "agent", today)


def test_invalid_scope_and_approval_permissions(tmp_path: Path) -> None:
    with pytest.raises(ValueError):
        ContextScope("owner-local", "../public", "ollama", True)
    with pytest.raises(ValueError):
        ApprovedSummary("agent", "guest", "fingerprint", "talk", "2026-12-23", "a\nb")
    directory = tmp_path / "insecure"
    directory.mkdir(mode=0o755)
    with pytest.raises(PermissionError):
        approve(
            directory,
            ApprovedSummary("agent", "peer", "identity", None, "2026-12-23", "Note"),
        )


def test_private_owner_routing_is_provider_and_mode_isolated(tmp_path: Path) -> None:
    def scope(
        provider: str,
        *,
        private: bool = True,
        authenticated: bool = True,
        text_only: bool = True,
    ) -> ContextScope | None:
        return owner_scope(
            authenticated=authenticated,
            private=private,
            lane="telegram",
            provider=provider,
            text_only=text_only,
        )

    assert scope("grid-ollama", authenticated=False) is None
    assert scope("mac-ollama", private=False) is None
    grid, mac, cloud, tools, unknown = (
        scope("grid-ollama"),
        scope("mac-ollama"),
        scope("claude"),
        scope("mac-ollama", text_only=False),
        scope("unknown"),
    )
    directory = tmp_path / "scoped"
    assert grid and mac and cloud and tools and unknown
    paths = [
        scoped_owner_paths(directory, item)
        for item in (grid, mac, cloud, tools, unknown)
    ]
    assert len({item.history for item in paths}) == len(paths)
    assert private_activity("approved", grid) == "approved"
    assert private_activity("approved", mac) == "approved"
    for item in (cloud, tools, unknown):
        assert private_activity("approved", item) == ""
    paths[0].history.touch(mode=0o600)
    paths[0].history.write_text("private")
    assert all(not item.history.exists() for item in paths[1:])
    paths[1].history.symlink_to(paths[0].history)
    with pytest.raises(PermissionError):
        scoped_owner_paths(directory, mac)


def test_active_guest_lease_and_owner_context(tmp_path: Path) -> None:
    gate = tmp_path / "gate.sqlite"
    identity = "a" * 64
    with closing(sqlite3.connect(gate)) as connection:
        connection.execute(
            "CREATE TABLE peers (id TEXT, topic TEXT, status TEXT, expires INTEGER)"
        )
        connection.execute(
            "INSERT INTO peers VALUES (?, ?, ?, ?)",
            (identity, "creative", "approved", 200),
        )
        connection.execute(
            "CREATE TABLE friendship_memory (peer TEXT, target TEXT, topic TEXT, "
            "remembered INTEGER, guest TEXT, reply TEXT)"
        )
        connection.execute(
            "INSERT INTO friendship_memory VALUES (?, ?, ?, ?, ?, ?)",
            (identity, "agent", "creative", 1797984000, "RAW GUEST", "RAW REPLY"),
        )
        connection.commit()
    friend = Friend("guest", identity, "Friend", "creative")
    assert active_guest_friends(gate, (friend,), now=199) == (friend,)
    assert active_guest_friends(gate, (friend,), now=200) == ()
    assert (
        active_guest_friends(
            gate, (Friend("guest", identity, "Friend", "wrong"),), now=199
        )
        == ()
    )
    directory = tmp_path / "approved"
    directory.mkdir(mode=0o700)
    approve(
        directory,
        ApprovedSummary(
            "agent", "guest", identity, "creative", "2026-12-23", "Discussed art."
        ),
    )
    local = ContextScope("owner-local", "telegram", "grid-ollama", True)
    remote = ContextScope("owner-remote", "telegram", "claude", True)

    def prompt(scope: ContextScope, friends: tuple[Friend, ...]) -> str:
        return owner_prompt(
            scope,
            friends,
            target="agent",
            today=date(2026, 12, 23),
            peer_ledger=gate,
            guest_ledger=gate,
            approvals=directory,
        )

    assert "Discussed art." in prompt(local, (friend,))
    assert "RAW" not in prompt(local, (friend,))
    assert prompt(remote, (friend,)) == ""
    with closing(sqlite3.connect(gate)) as connection:
        connection.execute("UPDATE peers SET status = 'revoked'")
        connection.commit()
    assert prompt(local, active_guest_friends(gate, (friend,), now=199)) == ""


def test_deployed_companion_helpers_support_python_312() -> None:
    for module in (companion_context, federated_activity):
        source = Path(module.__file__).read_text()
        ast.parse(source, feature_version=(3, 12))


def test_avatar_request_authentication_and_replay() -> None:
    key = b"k" * 32
    verifier = AvatarRequestVerifier(key)
    body = b'{"sender":"owner","channel":"im"}'
    nonce = "a" * 32
    timestamp = "1000"
    signed = (
        b"rubedo-owner-grid-v1\n"
        + timestamp.encode()
        + b"\n"
        + nonce.encode()
        + b"\n"
        + body
    )
    signature = hmac.digest(key, signed, "sha256").hex()
    assert not verifier.verify(body + b" ", timestamp, nonce, signature, now=1000)
    assert not verifier.verify(body, timestamp, nonce, "0" * 64, now=1000)
    assert not verifier.verify(body, timestamp, nonce, signature, now=1031)
    assert verifier.verify(body, timestamp, nonce, signature, now=1000)
    assert not verifier.verify(body, timestamp, nonce, signature, now=1001)


def test_peer_snapshot_is_bounded_and_fresh(tmp_path: Path) -> None:
    file = tmp_path / "snapshot"
    file.write_text(json.dumps({"issued": 1000, "context": "Only metadata"}))
    file.chmod(0o640)
    assert (
        read_peer_snapshot(file, now=1090, trusted_uid=os.geteuid()) == "Only metadata"
    )
    assert not read_peer_snapshot(file, now=1091, trusted_uid=os.geteuid())
    assert not read_peer_snapshot(file, now=999, trusted_uid=os.geteuid())
    file.chmod(0o666)
    assert not read_peer_snapshot(file, now=1000, trusted_uid=os.geteuid())
    link = tmp_path / "link"
    link.symlink_to(file)
    assert not read_peer_snapshot(link, now=1000, trusted_uid=os.geteuid())
