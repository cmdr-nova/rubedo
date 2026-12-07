"""Structured blocking & async questions (user-facing and agent-to-agent)
through the real daemon, SQLite ledger, Python kernel binding, and inbox."""

import json
import re
import unittest
from typing import Any
from urllib.error import HTTPError

from harness import Albedo, Provider, python, text, wait_until


def api_json(
    daemon: Albedo, method: str, path: str, body: object = None
) -> dict[str, Any]:
    with daemon.api(path, body, method=method) as response:
        return json.load(response)


def cell_outputs(history: dict[str, Any]) -> list[str]:
    return [
        json.loads(part["value"])["output"]
        for entry in history["items"]
        if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
        for part in entry["content"]
        if part["kind"] == "json" and part["field"] == "result"
    ]


class QuestionsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.handler = lambda req: text("ok")

        def reply(request: dict[str, Any]) -> object:
            return self.handler(request)

        self.provider = Provider(reply)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def say(self, session: str, words: str) -> None:
        self.app.prompt(session, words).close()
        self.app.idle(session)

    def test_blocking_question_pauses_turn_and_wakes_with_typed_answers(self) -> None:
        asked_id: list[str] = []

        def dispatch(request: dict[str, Any]) -> object:
            last = request["input"][-1]
            raw = json.dumps(last)
            if last.get("type") == "function_call_output":
                return text("all set")
            if "ask me blocking" in raw:
                return python(
                    """
q = await ask(
    [
        {
            "id": "auth",
            "label": "Auth",
            "question": "Which auth flow?",
            "options": [
                {"label": "Device code", "description": "Headless"},
                {"label": "Local callback", "description": "Browser"},
            ],
            "recommended": 0,
        },
        {
            "id": "scopes",
            "label": "Scopes",
            "question": "Which scopes?",
            "options": [{"label": "Read"}, {"label": "Write"}],
            "multi": True,
        },
        {
            "id": "notes",
            "label": "Notes",
            "question": "Any extra notes?",
            "options": [],
        },
    ],
    blocking=True,
    title="CLI auth design",
)
print("ASKED:" + q.id)
"""
                )
            match = re.search(r'<answers id=\\?"(q_[0-9a-f]+)', raw)
            if match:
                qid = match.group(1)
                asked_id.append(qid)
                return python(
                    f"""
got = await questions.get({qid!r})
assert got.status == "answered"
assert got.resolved.auth == "Device code"
assert got.resolved.scopes == ["Read", "deploy:preview"]
assert got.resolved.notes is None
assert got.answers.notes.skipped is True
print("VERIFIED:" + got.resolved.auth + ":" + ",".join(got.resolved.scopes))
"""
                )
            return text("ok")

        self.handler = dispatch
        session = self.app.session()
        self.say(session, "ask me blocking")

        # Blocking ask ended the turn cleanly without waiting for another model reply.
        listed = api_json(
            self.app, "GET", f"/extensions/questions/sessions/{session}?status=open"
        )
        self.assertEqual(len(listed["sets"]), 1)
        qset = listed["sets"][0]
        self.assertTrue(qset["blocking"])
        self.assertEqual(qset["title"], "CLI auth design")
        self.assertEqual(qset["revision"], 1)

        # Stale revision is rejected with 409 conflict.
        with self.assertRaises(HTTPError) as ctx:
            api_json(
                self.app,
                "POST",
                f"/extensions/questions/sets/{qset['id']}/answer",
                {"answers": {"auth": "Device code"}, "revision": 999},
            )
        self.assertEqual(ctx.exception.code, 409)

        # Submitting with valid revision settles the set and wakes the session.
        settled = api_json(
            self.app,
            "POST",
            f"/extensions/questions/sets/{qset['id']}/answer",
            {
                "answers": {
                    "auth": {"selected": ["Device code"], "custom": ""},
                    "scopes": {"selected": ["Read"], "custom": "deploy:preview"},
                    "notes": None,
                },
                "revision": qset["revision"],
            },
        )
        self.assertEqual(settled["status"], "answered")
        self.assertEqual(settled["resolved"]["auth"], "Device code")
        self.assertEqual(settled["resolved"]["scopes"], ["Read", "deploy:preview"])
        self.assertIsNone(settled["resolved"]["notes"])

        wait_until(
            lambda: (
                "VERIFIED:Device code:Read,deploy:preview"
                in "\n".join(cell_outputs(self.app.history(session)))
            ),
            seconds=20,
            message="session did not wake with verified typed answers",
        )
        # No open sets remain after answering.
        after = api_json(
            self.app, "GET", f"/extensions/questions/sessions/{session}?status=open"
        )
        self.assertEqual(after["sets"], [])

    def test_async_question_keeps_working_and_withdraw(self) -> None:
        step = [0]

        def dispatch(request: dict[str, Any]) -> object:
            last = request["input"][-1]
            if last.get("type") == "function_call_output":
                step[0] += 1
                if step[0] == 1:
                    # Agent keeps working in the SAME turn because blocking=False!
                    return python(
                        """
open_sets = await questions.list(status="open")
assert len(open_sets) == 1
assert open_sets[0].blocking is False
w = await questions.withdraw(open_sets[0].id, reason="found in config")
assert w.status == "withdrawn"
print("WITHDRAWN:" + w.id)
"""
                    )
                return text("finished async flow")
            return python(
                """
q = await ask(
    [
        {
            "id": "mode",
            "label": "Mode",
            "question": "Fast or safe?",
            "options": ["Fast", "Safe"],
        }
    ],
    blocking=False,
    title="Async check",
)
print("ASYNC_OPEN:" + q.id)
"""
            )

        self.handler = dispatch
        session = self.app.session()
        self.say(session, "start async")
        joined = "\n".join(cell_outputs(self.app.history(session)))
        self.assertIn("ASYNC_OPEN:q_", joined)
        self.assertIn("WITHDRAWN:q_", joined)
        listed = api_json(
            self.app, "GET", f"/extensions/questions/sessions/{session}?status=open"
        )
        self.assertEqual(listed["sets"], [])

    def test_subagent_cannot_ask_user_and_agent_to_agent_typed_answers(self) -> None:
        spawned = [False]

        def dispatch(request: dict[str, Any]) -> object:
            last = request["input"][-1]
            raw = json.dumps(last)
            if last.get("type") == "function_call_output":
                if "CHILD_SPAWNED" in raw:
                    return text("spawned child")
                if "PARENT_ANSWERED" in raw:
                    return text("answered child")
                if "CHILD_VERIFIED" in raw:
                    return text("child done")
                return text("ok")

            # Parent receives <question-request id="..."> from child and answers via
            # questions.answer!
            req_match = re.search(r'<question-request id=\\?"(q_[0-9a-f]+)', raw)
            if req_match:
                qid = req_match.group(1)
                return python(
                    f"""
settled = await questions.answer({qid!r}, {{"target": "release"}})
assert settled.status == "answered"
assert settled.resolved.target == "release"
print("PARENT_ANSWERED:" + settled.id)
"""
                )

            # Child wakes with <answers id="..."> from parent and verifies typed value!
            ans_match = re.search(r'<answers id=\\?"(q_[0-9a-f]+)', raw)
            if ans_match:
                qid = ans_match.group(1)
                return python(
                    f"""
got = await questions.get({qid!r})
assert got.resolved.target == "release"
print("CHILD_VERIFIED:" + got.resolved.target)
"""
                )

            # Parent initial trigger: spawn a child named "scout" once.
            if "spawn scout" in raw and not spawned[0]:
                spawned[0] = True
                return python(
                    """
models = await agents.models()
child = await agents.self.spawn(
    "check subagent questions", name="scout", model=models[0]
)
print("CHILD_SPAWNED:" + child.id)
"""
                )

            # Child's initial task: try asking user (must fail forbidden), then ask
            # parent!
            if "check subagent questions" in raw:
                return python(
                    """
failed = False
try:
    await ask([{"question": "Should fail?"}])
except QuestionsError as err:
    failed = "subagents cannot ask the user" in str(err)
assert failed, "subagent ask(to=None) must be refused"

q = await ask(
    [
        {
            "id": "target",
            "label": "Target",
            "question": "Which branch should I rebase onto?",
            "options": [{"label": "main"}, {"label": "release"}],
        }
    ],
    blocking=True,
    title="Rebase target",
    to="parent",
)
print("CHILD_ASKED_PARENT:" + q.id)
"""
                )

            return text("ok")

        self.handler = dispatch
        parent = self.app.session()
        self.say(parent, "spawn scout")

        parent_out = "\n".join(cell_outputs(self.app.history(parent)))
        m = re.search(r"CHILD_SPAWNED:([A-Za-z0-9_-]+)", parent_out)
        assert m is not None, f"spawn output: {parent_out!r}"
        child_id = m.group(1)

        # Wait until parent answered the child's question request.
        try:
            wait_until(
                lambda: (
                    "PARENT_ANSWERED:q_"
                    in "\n".join(cell_outputs(self.app.history(parent)))
                ),
                seconds=10,
                message="parent did not answer child's question request",
            )
        except AssertionError as exc:
            raise AssertionError(
                f"{exc}\nparent={cell_outputs(self.app.history(parent))!r}\nchild={cell_outputs(self.app.history(child_id))!r}"
            ) from None

        # Verify child woke up with parent's typed answer!
        wait_until(
            lambda: (
                "CHILD_VERIFIED:release"
                in "\n".join(cell_outputs(self.app.history(child_id)))
            ),
            seconds=25,
            message="child did not wake with parent's typed answer",
        )


if __name__ == "__main__":
    unittest.main()
