"""Structured blocking and async questions to the user or to another agent.

Binds `ask(...)` and `questions.*` to the `questions` extension's host route
(extensions/questions/src/albedo_ext_questions).
"""

import builtins
from collections.abc import Mapping, Sequence
from dataclasses import dataclass

from albedo_api import Host, PythonApi, Record


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("questions plugin not initialized")
    return _STATE.host


async def _host_dict(method: str, args: dict[str, object]) -> dict[str, object]:
    reply = await _host()(method, args)
    if not isinstance(reply, dict):
        raise TypeError(f"expected dict from {method}, got {type(reply).__name__}")
    return reply


class AnswerRecord(Record):
    """Typed answer for one question: .selected, .indices, .custom, .skipped, .value."""

    selected: list[str]
    indices: list[int]
    custom: str
    skipped: bool
    value: object


class QuestionSet(Record):
    """One structured question set returned by `ask`, `questions.get`,
    `questions.list`, etc.

    `.resolved` maps each question id to its typed answer (`str | list[str] | None`)
    once settled (or `None` while still open). `.answers` maps each question id
    to an `AnswerRecord` (`selected`, `indices`, `custom`, `skipped`, `value`).
    `.settled_via` is where the person settled it ("discord", "terminal",
    "web"), or "" when their client did not say.
    """

    id: str
    session_id: str
    asker_name: str
    target_session_id: str | None
    target_name: str
    title: str
    blocking: bool
    status: str
    questions: list[Record]
    answers: Record | None
    resolved: Record | None
    reason: str
    settled_via: str
    revision: int
    created_at: int
    updated_at: int
    settled_at: int | None


def wrap_set(raw: dict[str, object]) -> QuestionSet:
    data = dict(raw)
    raw_qs = data.get("questions")
    if isinstance(raw_qs, list):
        data["questions"] = [Record(q) if isinstance(q, dict) else q for q in raw_qs]
    raw_answers = data.get("answers")
    if isinstance(raw_answers, dict):
        data["answers"] = Record(
            {
                k: AnswerRecord(v) if isinstance(v, dict) else v
                for k, v in raw_answers.items()
            }
        )
    raw_resolved = data.get("resolved")
    if isinstance(raw_resolved, dict):
        data["resolved"] = Record(raw_resolved)
    return QuestionSet(data)


def _normalize_target(to: object) -> str | None:
    if to is None:
        return None
    target = getattr(to, "id", to)
    if not isinstance(target, str) or not target.strip():
        raise TypeError(
            'ask(..., to=...): to must be None (user), "parent", '
            "an agent name, a session id, or an agent handle"
        )
    return target.strip()


async def ask(
    questions: Sequence[Mapping[str, object]],
    *,
    blocking: bool = True,
    title: str | None = None,
    to: object = None,
) -> QuestionSet:
    """Ask 1-8 structured questions to the user (`to=None`, root sessions only)
    or to another agent (`to="parent"`, child/sibling name, agent handle, or
    session id).

    By default (`blocking=True`), ends this turn once the cell finishes and
    wakes the session with `<answers>` once answered. Pass `blocking=False`
    (async) to keep working immediately while waiting for answers.
    """
    if isinstance(questions, (str, bytes)) or not isinstance(questions, Sequence):
        raise TypeError("ask(questions, ...): questions must be a sequence of dicts")
    if not isinstance(blocking, bool):
        raise TypeError("ask(..., blocking=...): blocking must be bool")
    if title is not None and not isinstance(title, str):
        raise TypeError("ask(..., title=...): title must be str or None")
    payload: dict[str, object] = {
        "questions": [dict(q) for q in questions],
        "blocking": blocking,
    }
    if title is not None:
        payload["title"] = title
    target = _normalize_target(to)
    if target is not None:
        payload["to"] = target
    return wrap_set(await _host_dict("questions.ask", payload))


class Questions:
    """Manage structured question sets asked by or addressed to this session."""

    async def ask(
        self,
        questions: Sequence[Mapping[str, object]],
        *,
        blocking: bool = True,
        title: str | None = None,
        to: object = None,
    ) -> QuestionSet:
        """Ask structured questions (alias for top-level `ask(...)`)."""
        return await ask(questions, blocking=blocking, title=title, to=to)

    async def list(
        self,
        *,
        status: str | None = None,
        incoming: bool = False,
    ) -> builtins.list[QuestionSet]:
        """List question sets asked by or addressed to this session."""
        payload: dict[str, object] = {"incoming": bool(incoming)}
        if status is not None:
            payload["status"] = status
        raw = await _host()("questions.list", payload)
        if not isinstance(raw, list):
            raise TypeError(
                f"expected list from questions.list, got {type(raw).__name__}"
            )
        sets: builtins.list[QuestionSet] = []
        for item in raw:
            if not isinstance(item, dict):
                raise TypeError("malformed questions.list entry")
            sets.append(wrap_set(item))
        return sets

    async def get(self, id: str) -> QuestionSet:
        """Fetch one question set by id with typed `.resolved` and `.answers`."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("questions.get(id): id must be a non-empty string")
        return wrap_set(await _host_dict("questions.get", {"id": id.strip()}))

    async def answer(
        self,
        id: str,
        answers: Mapping[str, object],
    ) -> QuestionSet:
        """Answer an open question set addressed to this agent.

        `answers` maps question id -> option label, 0-based index, list of
        labels/indices (for multi-select), custom text, `{selected, custom}`,
        or None (blank/skipped). Unspecified questions are recorded as blank.
        """
        if not isinstance(id, str) or not id.strip():
            raise TypeError(
                "questions.answer(id, answers): id must be a non-empty string"
            )
        if not isinstance(answers, Mapping):
            raise TypeError("questions.answer(id, answers): answers must be a mapping")
        return wrap_set(
            await _host_dict(
                "questions.answer",
                {"id": id.strip(), "answers": dict(answers)},
            )
        )

    async def dismiss(self, id: str, *, reason: str = "") -> QuestionSet:
        """Decline an open question set addressed to this agent."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("questions.dismiss(id): id must be a non-empty string")
        return wrap_set(
            await _host_dict("questions.dismiss", {"id": id.strip(), "reason": reason})
        )

    async def withdraw(self, id: str, *, reason: str = "") -> QuestionSet:
        """Withdraw an open question set you asked (e.g. an async question you
        resolved yourself)."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("questions.withdraw(id): id must be a non-empty string")
        return wrap_set(
            await _host_dict("questions.withdraw", {"id": id.strip(), "reason": reason})
        )

    async def wait(self, id: str) -> QuestionSet:
        """Promote an open async question set you asked to blocking and end
        this turn until it is answered."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("questions.wait(id): id must be a non-empty string")
        return wrap_set(await _host_dict("questions.wait", {"id": id.strip()}))


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {
        "ask": ask,
        "questions": Questions(),
        "QuestionsError": api.HostError,
    }
