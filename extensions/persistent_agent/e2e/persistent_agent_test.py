"""persistent-agent, discovered and selected in the real daemon, writes the
agent's own memories in the background through the request its turn just
sent, and a fold shows them as the agent's own turns.

The planner's rules (which memories merge, when, and within what budget) are
checked in extensions/persistent_agent/test; the fold's mechanics are
coding-lcm's, in apps/albedo/test/albedo/composition/lcm_test.gleam. This
scenario keeps the wiring only the assembled daemon has: the extension's
settings file, the session selection over HTTP, the background former, and
the stored memory nodes."""

import json
import sqlite3
import time
import unittest
from typing import Any

from harness import Albedo, Provider, exclusive, system_prompt, text

FORM = "It is time to form a new memory"
LONG = "lorem ipsum dolor sit amet " * 200
SETTINGS = {
    "foldTokens": 10000,
    "tailTokens": 3000,
    "memoryTokens": 9000,
    "chunkTokens": 1000,
}


def last_user(request: dict[str, Any]) -> str:
    for item in reversed(request["input"]):
        if item.get("role") == "user":
            content = item.get("content")
            return content if isinstance(content, str) else json.dumps(content)
    return ""


def contents(request: dict[str, Any]) -> list[tuple[Any, str]]:
    return [
        (item.get("role"), json.dumps(item.get("content", "")))
        for item in request["input"]
    ]


class Scenario(unittest.TestCase):
    """A session on one daemon, with the fake provider's script and helpers."""

    def start(self, settings: dict[str, Any]) -> None:
        self.formed = 0

        def reply(request: dict[str, Any]) -> Any:
            if FORM in last_user(request):
                self.formed += 1
                return text(f"MEMORY-{self.formed}: what i lived")
            return text("answer")

        # Usage in proportion to what each reply read and wrote, so the sizes
        # the daemon learns from it follow the text.
        self.provider = Provider(reply, usage="proportional")
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.write_extensions({"persistent-agent": settings})

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def select(self, name: str) -> None:
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {name: True}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()

    def turn(self, prompt: str) -> None:
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)

    def compact(self) -> dict[str, Any]:
        result = self.app.compact(self.session, {})
        self.app.idle(self.session)
        return result

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def formations(self) -> list[dict[str, Any]]:
        return [r for r in self.requests() if FORM in last_user(r)]

    def await_formations(self, count: int) -> None:
        deadline = time.monotonic() + 30
        while len(self.formations()) < count:
            self.assertLess(time.monotonic(), deadline, "no memory formed")
            time.sleep(0.1)
        self.app.idle(self.session)

    def rows(self, sql: str, *args: Any) -> list[tuple[Any, ...]]:
        db = sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)
        try:
            return db.execute(sql, args).fetchall()
        finally:
            db.close()


# exclusive: the fixture writes persistent-agent's settings into extensions.json
@exclusive
class PersistentAgentTests(Scenario):
    def test_memories_form_through_the_turns_request_and_fold_in_as_its_turns(
        self,
    ) -> None:
        self.start(SETTINGS)
        self.select("persistent-agent")
        for n in range(3):
            self.turn(f"prompt {n} " + LONG)
        self.await_formations(3)
        # A memory forms through the request the turn just sent: same tools,
        # same instructions, the turn's input with one question appended.
        formation = self.formations()[0]
        turn = next(
            r
            for r in reversed(self.requests())
            if FORM not in last_user(r) and r["input"] == formation["input"][:-1]
        )
        self.assertEqual(turn["tools"], formation["tools"])
        self.assertEqual(system_prompt(turn), system_prompt(formation))
        self.assertIn("prompt 0 lorem ipsum", last_user(formation))

        # A fold shows the memories as the agent's own answers, without notes.
        self.assertEqual(self.compact()["state"], "compacted")
        self.turn("after the fold")
        sent = contents(self.requests()[-1])
        first_memory = next(
            index
            for index, (role, content) in enumerate(sent)
            if role == "assistant" and "MEMORY-1" in content
        )
        self.assertEqual(sent[first_memory - 1][0], "user")
        self.assertNotIn("compaction notes", json.dumps(sent))
        self.assertIn("after the fold", json.dumps(sent))
        voices = {
            voice
            for (voice,) in self.rows(
                "SELECT voice FROM lcm_compaction_node WHERE session=?", self.session
            )
        }
        self.assertEqual(voices, {"memory"})


if __name__ == "__main__":
    unittest.main()
