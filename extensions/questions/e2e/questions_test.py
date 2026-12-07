"""A blocking question asked from the Python kernel pauses the turn, appears
on the questions extension's HTTP routes, and wakes the kernel with typed
answers.

The question set rules are albedo_questions' (packages/albedo_questions/test).
Only the assembled daemon carries a question from the kernel binding to the
extension's service and the answer back to the waiting cell."""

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


if __name__ == "__main__":
    unittest.main()
