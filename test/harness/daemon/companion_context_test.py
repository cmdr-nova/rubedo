"""Provider history and approved memories must not cross trust boundaries."""

from datetime import date
from pathlib import Path

import pytest
from companion_context import (
    ApprovedSummary,
    ContextScope,
    approve,
    history_paths,
    private_activity,
    private_summaries,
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
