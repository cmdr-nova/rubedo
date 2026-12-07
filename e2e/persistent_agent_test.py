"""persistent-agent writes the agent's own dated memories in the background,
through the request its turn just sent, and folds them in as the agent's own
turns; coding-lcm keeps its notes after its stored summaries; the former
`lcm` name is migrated to `coding-lcm`."""

import json
import re
import sqlite3
import time
import unittest
from collections.abc import Callable, Sequence
from typing import Any

import fake_provider
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    conversation,
    exclusive,
    python,
    system_prompt,
    text,
    wait_until,
)

FORM = "It is time to form a new memory"
FROM_ROWS = "You are remembering a stretch of your own life"
MERGE = "Consolidate them into one memory"
LEAF = "for another coding agent"
NOTES = "keeping notes for yourself"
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


def cut_reply(cut: str) -> Reply:
    """A responses reply its output limit stopped after `cut`."""
    message = {
        "id": "message",
        "type": "message",
        "role": "assistant",
        "status": "incomplete",
        "content": [{"type": "output_text", "text": cut, "annotations": []}],
    }
    response = {
        "id": "fixture",
        "status": "incomplete",
        "incomplete_details": {"reason": "max_output_tokens"},
        "output": [message],
    }
    return Reply("raw", events=[{"type": "response.incomplete", "response": response}])


def written(summary: str) -> int:
    """The output tokens the proportional fixture reports for writing
    `summary`."""
    return fake_provider.proportional_usage(0, text(summary))["output_tokens"]


def unreported(reply: Reply) -> Reply:
    """`reply` without the fixture's flat usage; usage a test names stays."""
    if isinstance(reply.usage, fake_provider.DefaultUsage):
        reply.usage = None
    return reply


def held(frontier: Sequence[tuple[Any, ...]]) -> int:
    """What `frontier` takes as the daemon sizes memories: the output tokens
    the fixture reported for writing each."""
    return sum(written(summary) for _, summary in frontier)


def contents(request: dict[str, Any]) -> list[tuple[Any, str]]:
    return [
        (item.get("role"), json.dumps(item.get("content", "")))
        for item in request["input"]
    ]


class Scenario(unittest.TestCase):
    """A session on one daemon, with the fake provider's script and helpers."""

    def start(
        self,
        settings: dict[str, Any] | None = None,
        memory: str = "",
        merge: Reply | Callable[[dict[str, Any]], Reply] | None = None,
        leaf: Reply | Callable[[dict[str, Any]], Reply] | None = None,
        answer: Callable[[dict[str, Any]], Reply] = lambda _request: text("answer"),
        reported: bool = True,
    ) -> None:
        self.formed = 0
        self.memory = memory
        merge = merge or text("CONSOLIDATED: the whole stretch")
        leaf = leaf or text("SPEC: the user asked for things")
        self.code: str | None = None

        def reply(request: dict[str, Any]) -> Reply:
            instructions = system_prompt(request)
            if FORM in last_user(request):
                self.formed += 1
                return text(f"MEMORY-{self.formed}: what i lived{self.memory}")
            if MERGE in instructions:
                return merge if isinstance(merge, Reply) else merge(request)
            if FROM_ROWS in instructions:
                return text("REMEMBERED-NOW: from the rows")
            if LEAF in instructions or LEAF in last_user(request):
                return leaf if isinstance(leaf, Reply) else leaf(request)
            if NOTES in instructions:
                return text("NOTES-TEXT")
            if (
                self.code is not None
                and request["input"][-1].get("type") != "function_call_output"
            ):
                return python(self.code)
            return answer(request)

        # Usage in proportion to what each reply read and wrote, so sizes the
        # daemon learns from it (memories, the estimate's correction) follow
        # the text; or none at all, as a route that reports nothing.
        if reported:
            self.provider = Provider(reply, usage="proportional")
        else:
            self.provider = Provider(lambda request: unreported(reply(request)))
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            if settings is not None:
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

    def compact(self, strategy: str | None = None) -> dict[str, Any]:
        body = {} if strategy is None else {"strategy": strategy}
        response = self.app.compact(self.session, body)
        result = response
        self.app.idle(self.session)
        return result

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def merged(self) -> list[tuple[str, ...]]:
        """The memory ids each merge request joined, in request order."""
        return [
            tuple(re.findall(r"[Mm]emory #(\d+)", json.dumps(conversation(r))))
            for r in self.requests()
            if MERGE in system_prompt(r)
        ]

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

    def retrieve(self, call: str, arguments: dict[str, Any]) -> dict[str, Any]:
        self.code = f"import json\nprint(json.dumps(await {call}(**{arguments!r})))"
        self.turn("retrieve fixture")
        self.code = None
        output = next(
            item["output"]
            for item in reversed(self.requests()[-1]["input"])
            if item.get("type") == "function_call_output"
        )
        return json.loads(cell_output(output))

    def assert_trigger_tokens(self, expected: int) -> None:
        with self.app.api(f"/sessions/{self.session}/context") as response:
            compaction = json.load(response)["compaction"]
        self.assertEqual(compaction["strategy"], "persistent-agent")
        self.assertEqual(compaction["trigger_tokens"], expected)

    def set_window(self, tokens: int) -> None:
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"context_window": tokens},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()


# exclusive: the fixture writes persistent-agent's settings into extensions.json
@exclusive
class PersistentAgentTests(Scenario):
    def test_a_memory_forms_through_the_turns_own_request(self) -> None:
        self.start(SETTINGS)
        self.select("persistent-agent")
        self.turn("first " + LONG)
        self.await_formations(1)
        formation = self.formations()[0]
        turn = next(
            r
            for r in reversed(self.requests())
            if FORM not in last_user(r) and r["input"] == formation["input"][:-1]
        )
        self.assertEqual(turn["tools"], formation["tools"])
        self.assertEqual(system_prompt(turn), system_prompt(formation))
        self.assertIn("the message at", last_user(formation))
        self.assertIn("first lorem ipsum", last_user(formation))

        # The provider saw the formation request; its reply is stored after.
        def pending() -> list[tuple[Any, ...]]:
            return self.rows(
                "SELECT summary FROM lcm_pending_memory WHERE session=?", self.session
            )

        wait_until(pending, 10, "the formed memory was never stored")
        self.assertEqual(pending(), [("MEMORY-1: what i lived",)])

    def test_the_former_survives_a_kernel_restart_and_stops_when_disabled(self) -> None:
        # The former is a BEAM process, so no pid records it; a formed
        # memory is the observable effect. A kernel restart drops the
        # kernel and keeps the composition, so forming must continue.
        # Disabling the extension retires the composition, so no new
        # memory forms from later turns.
        self.start(SETTINGS)
        self.select("persistent-agent")
        self.turn("first " + LONG)
        self.await_formations(1)

        with self.app.api(f"/sessions/{self.session}/kernel/restart", {}) as response:
            json.load(response)
        self.turn("second " + LONG)
        self.await_formations(2)

        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"persistent-agent": False}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            self.assertEqual(json.load(response)["session"]["state"], "applied")
        self.turn("third " + LONG)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            self.assertEqual(
                len(self.formations()),
                2,
                "a memory formed after persistent-agent was disabled",
            )
            time.sleep(0.1)

    def test_a_fold_shows_memories_as_the_agents_own_turns_without_notes(self) -> None:
        self.start(SETTINGS)
        self.select("persistent-agent")
        for n in range(3):
            self.turn(f"prompt {n} " + LONG)
        self.await_formations(3)
        self.assertEqual(self.compact()["state"], "compacted")
        self.turn("after the fold")
        sent = contents(self.requests()[-1])
        first_memory = next(
            index
            for index, (role, content) in enumerate(sent)
            if role == "assistant" and "MEMORY-1" in content
        )
        role, question = sent[first_memory - 1]
        self.assertEqual(role, "user")
        self.assertIn("What do you remember from then?", question)
        self.assertIn("UTC", question)
        self.assertNotIn("compaction notes", json.dumps(sent))
        self.assertIn("after the fold", json.dumps(sent))
        voices = {
            voice
            for (voice,) in self.rows(
                "SELECT voice FROM lcm_compaction_node WHERE session=?", self.session
            )
        }
        self.assertEqual(voices, {"memory"})

    def test_memories_past_their_budget_are_consolidated(self) -> None:
        self.start(SETTINGS, memory=" " + LONG)
        self.select("persistent-agent")
        for n in range(4):
            self.turn(f"prompt {n} " + LONG)
        self.await_formations(3)
        self.app.write_extensions(
            {"persistent-agent": {**SETTINGS, "memoryTokens": 2500}}
        )
        self.assertEqual(self.compact()["state"], "compacted")
        self.assertTrue(any(MERGE in system_prompt(r) for r in self.requests()))
        self.turn("after consolidating")
        sent = json.dumps(contents(self.requests()[-1]))
        self.assertIn("Consolidated memory #", sent)
        self.assertIn("CONSOLIDATED: the whole stretch", sent)

    def test_memories_consolidate_by_level_within_their_budget(self) -> None:
        def merge(request: dict[str, Any]) -> Reply:
            # Write as much as the merge is asked for, against what it joins.
            share = re.findall(
                r"about (half|a third|a quarter) as long", system_prompt(request)
            )[0]
            joined = len(json.dumps(conversation(request)))
            parts = {"half": 2, "a third": 3, "a quarter": 4}[share]
            return text("CONSOLIDATED " + "word " * (joined // parts // 5))

        budget = 2500
        self.start(
            {**SETTINGS, "memoryTokens": budget}, memory=" " + "m" * 1500, merge=merge
        )
        self.select("persistent-agent")
        for n in range(24):
            self.turn(f"prompt {n} " + LONG)
            self.await_formations(n + 1)
            if n % 4 == 3:
                self.assertEqual(self.compact()["state"], "compacted")
        nodes = self.rows(
            "SELECT n.id, n.depth, n.summary, e.parent FROM lcm_compaction_node n"
            " LEFT JOIN lcm_compaction_edge e ON e.child = n.id WHERE n.session=?",
            self.session,
        )
        children = {}
        for _, depth, _, parent in nodes:
            children.setdefault(parent, []).append(depth)
        depths = {node: depth for node, depth, _, _ in nodes}
        # Four memories of one level make one a level up; a pair, when the
        # budget needs a merge before four have formed.
        merged = [below for parent, below in children.items() if parent is not None]
        self.assertIn([0, 0, 0, 0], merged)
        for below in merged:
            self.assertTrue(below == [below[0]] * 4 or len(below) == 2, below)
        self.assertGreaterEqual(max(depths.values()), 2)
        # Memories older than the newest group fit the budget; the newest
        # group stays as written even when it leaves the whole over it.
        frontier = self.rows(
            "SELECT n.depth, n.summary FROM lcm_compaction_node n"
            " LEFT JOIN lcm_compaction_edge e ON e.child = n.id"
            " WHERE n.session=? AND e.child IS NULL ORDER BY n.first_seq, n.id",
            self.session,
        )
        leaves = len(frontier) - next(
            (i + 1 for i, (depth, _) in reversed(list(enumerate(frontier))) if depth),
            0,
        )
        newest = (leaves - 1) % 4 + 1 if leaves else 0
        older = frontier[: len(frontier) - newest]
        self.assertLessEqual(sum(written(summary) for _, summary in older), budget)
        # The newest memory is still the one the agent wrote.
        newest = max(nodes, key=lambda node: node[0] if node[1] == 0 else -1)
        self.assertIsNone(newest[3])
        # Every memory names the provider request whose reply it is.
        linked = self.rows(
            "SELECT COUNT(*) FROM lcm_compaction_node n JOIN provider_requests r"
            " ON r.id = n.written_by AND r.session = n.session WHERE n.session=?",
            self.session,
        )
        self.assertEqual(linked, [(len(nodes),)])

    def test_a_merge_cut_at_its_output_limit_keeps_the_memories_it_joins(self) -> None:
        merge = cut_reply("CUT-OFF " + "half a memory " * 200)
        self.start(SETTINGS, memory=" " + LONG, merge=merge)
        self.select("persistent-agent")
        for n in range(4):
            self.turn(f"prompt {n} " + LONG)
        self.await_formations(3)
        self.app.write_extensions(
            {"persistent-agent": {**SETTINGS, "memoryTokens": 2500}}
        )
        self.assertEqual(self.compact()["state"], "compacted")
        self.assertTrue(any(MERGE in system_prompt(r) for r in self.requests()))
        self.turn("after the cut merge")
        sent = json.dumps(contents(self.requests()[-1]))
        self.assertNotIn("CUT-OFF", sent)
        self.assertNotIn("Consolidated memory #", sent)
        self.assertIn("MEMORY-1", sent)
        self.assertEqual(
            self.rows(
                "SELECT COUNT(*) FROM lcm_compaction_node WHERE session=? AND depth>0",
                self.session,
            ),
            [(0,)],
        )
        # The next fold does not ask for the batch that failed again.
        failed = self.merged()
        self.assertEqual(self.compact()["state"], "compacted")
        self.assertEqual(self.merged()[: len(failed)], failed)
        self.assertNotIn(failed[0], self.merged()[len(failed) :])

    def consolidation_frontier(
        self, retained: int = 50, count: int = 9
    ) -> list[tuple[Any, ...]]:
        self.merge_batches: list[list[tuple[Any, ...]]] = []

        def merge(request: dict[str, Any]) -> Reply:
            sent = json.dumps(conversation(request))
            batch = [node for node in self.frontier() if node[1] in sent]
            self.merge_batches.append(batch)
            size = sum(len(summary) for _, summary in batch) * retained // 100
            return text("MERGED:" + "m" * (size - len("MERGED:")))

        self.start(
            {
                **SETTINGS,
                "foldTokens": 1_000_000,
                "tailTokens": 1001,
                "memoryTokens": 900_000,
            },
            memory="x" * 2000,
            merge=merge,
        )
        self.select("persistent-agent")
        for n in range(count):
            self.turn(f"SOURCE-{n} " + LONG)
            self.await_formations(n + 1)
            wait_until(
                lambda n=n: (
                    len(
                        self.rows(
                            "SELECT id FROM lcm_pending_memory WHERE session=?",
                            self.session,
                        )
                    )
                    == n + 1
                ),
                30,
                "memory was not saved",
            )
        self.assertEqual(self.compact()["state"], "compacted")
        frontier = self.frontier()
        self.assertEqual(len(frontier), count)
        return frontier

    def frontier(self) -> list[tuple[Any, ...]]:
        return self.rows(
            "SELECT n.id,n.summary FROM lcm_compaction_node n "
            "LEFT JOIN lcm_compaction_edge e ON e.child=n.id "
            "WHERE n.session=? AND e.child IS NULL ORDER BY n.first_seq,n.id",
            self.session,
        )

    def consolidate_below(self, before: Sequence[tuple[Any, ...]]) -> int:
        """Sets memoryTokens just below what `before` holds, compacts, and
        answers the budget."""
        budget = held(before) - 100
        self.app.write_extensions(
            {
                "persistent-agent": {
                    **SETTINGS,
                    "foldTokens": 1_000_000,
                    "memoryTokens": budget,
                }
            }
        )
        self.assertNotEqual(self.compact()["state"], "failed")
        return budget

    def test_old_memories_merge_four_of_a_level_and_stay_retrievable(self) -> None:
        before = self.consolidation_frontier()
        budget = self.consolidate_below(before)
        # Down to six tenths of the budget, the oldest groups of four go
        # first; the newest memory keeps its detail.
        groups = [before[0:4], before[4:8]]
        self.assertEqual(sorted(self.merge_batches), groups)
        after = self.frontier()
        self.assertEqual(len(after), 3)
        self.assertEqual(after[-1], before[-1])
        self.assertLessEqual(held(after), budget * 6 // 10)
        formed = len(self.formations())
        for parent, group in zip(after, groups, strict=False):
            described = self.retrieve("lcm.describe", {"id": parent[0]})
            self.assertEqual(described["children"], [node for node, _ in group])
            self.assertEqual(
                [child["summary"] for child in described["child_segments"]],
                [summary for _, summary in group],
            )
        source = self.retrieve("lcm.expand", {"id": after[0][0], "limit": 8000})
        self.assertIn("SOURCE-0", source["content"])
        self.assertIn("SOURCE-0", json.dumps(self.app.history(self.session)))
        # Each retrieval turn carries a memory's worth of rows, so each forms a
        # memory in the background after it ends; a compaction while one is
        # still forming would find the session busy.
        self.await_formations(formed + 3)
        # A merged memory waits for three more of its level: a fold within
        # the budget merges nothing again.
        self.assertEqual(self.compact()["state"], "compacted")
        self.assertEqual(len(self.merge_batches), 2)
        self.turn("continue after consolidating")
        self.assertIn("MERGED:", json.dumps(contents(self.requests()[-1])))

    def test_merge_saving_less_than_ten_percent_keeps_frontier_and_turn_resumes(
        self,
    ) -> None:
        before = self.consolidation_frontier(retained=95)
        self.consolidate_below(before)
        # Both groups of four are refused, the round falls back to pairs, and
        # a refused pair ends it.
        pairs = [before[i : i + 2] for i in range(0, 8, 2)]
        self.assertEqual(sorted(self.merge_batches[:2]), [before[0:4], before[4:8]])
        self.assertEqual(sorted(self.merge_batches[2:]), pairs)
        self.assertEqual(self.frontier(), before)
        self.assertEqual(
            self.rows(
                "SELECT e.child FROM lcm_compaction_edge e "
                "JOIN lcm_compaction_node n ON n.id=e.parent WHERE n.session=?",
                self.session,
            ),
            [],
        )
        self.turn("continue after rejected consolidation")
        self.assertIn("MEMORY-1", json.dumps(contents(self.requests()[-1])))
        source = self.retrieve("lcm.expand", {"id": before[0][0], "limit": 8000})
        self.assertIn("SOURCE-0", source["content"])
        self.assertIn("SOURCE-0", json.dumps(self.app.history(self.session)))

    def test_the_context_meter_reads_a_configured_fold_point(self) -> None:
        # The meter draws compaction where the strategy folds: foldTokens, or
        # 85% of a smaller window, never a share of the window it guessed.
        self.start(SETTINGS)
        self.select("persistent-agent")
        self.turn("first")
        self.assert_trigger_tokens(SETTINGS["foldTokens"])
        self.set_window(10000)
        self.turn("second")
        self.assert_trigger_tokens(8500)

    def test_switching_from_coding_lcm_re_forms_recent_leaves_in_its_voice(
        self,
    ) -> None:
        self.start(SETTINGS)
        for n in range(3):
            self.turn(f"prompt {n} " + LONG)
        self.assertEqual(self.compact("coding-lcm")["state"], "compacted")
        self.assertEqual(
            self.rows(
                "SELECT voice FROM lcm_compaction_node WHERE session=?", self.session
            ),
            [("spec",)],
        )
        self.assertEqual(self.compact("persistent-agent")["state"], "compacted")
        nodes = self.rows(
            (
                "SELECT voice,summary FROM lcm_compaction_node WHERE session=? AND "
                "depth=0 ORDER BY first_seq"
            ),
            self.session,
        )
        self.assertEqual(nodes[0], ("memory", "REMEMBERED-NOW: from the rows"))

    def test_a_forced_fold_re_forms_an_old_leaf_cut_at_its_output_limit(self) -> None:
        cutting = [True]

        def leaf(_request: dict[str, Any]) -> Reply:
            if cutting[0]:
                return cut_reply("CUT-SPEC " + "half a spec " * 200)
            return text("SPEC: the user asked for things " + "in detail " * 120)

        self.start({**SETTINGS, "reformDays": 0}, leaf=leaf)
        for n in range(3):
            self.turn(f"prompt {n} " + LONG)
        self.assertEqual(self.compact("coding-lcm")["state"], "compacted")
        cutting[0] = False
        for n in range(3, 6):
            self.turn(f"prompt {n} " + LONG)
        self.assertEqual(self.compact("coding-lcm")["state"], "compacted")
        leaves = (
            "SELECT voice,cut_off,summary FROM lcm_compaction_node WHERE session=? AND "
            "depth=0 ORDER BY first_seq"
        )
        self.assertEqual(
            [row[:2] for row in self.rows(leaves, self.session)],
            [("spec", 1), ("spec", 0)],
        )
        # With reformDays 0 only the newest leaf is recent; the older one is
        # re-formed because it was cut off, long as it is.
        self.assertEqual(self.compact("persistent-agent")["state"], "compacted")
        self.assertEqual(
            self.rows(leaves, self.session)[0],
            ("memory", 0, "REMEMBERED-NOW: from the rows"),
        )


def responded(n: int, item: dict[str, Any], usage: dict[str, Any]) -> Reply:
    """A Responses reply as Codex sends it: encrypted reasoning, then `item`."""
    reasoning = {
        "type": "reasoning",
        "id": f"reasoning-{n}",
        "summary": [],
        "encrypted_content": "opaque" * 300,
    }
    response = {
        "id": f"response-{n}",
        "status": "completed",
        "output": [reasoning, item],
        "usage": usage,
    }
    return Reply("raw", events=[{"type": "response.completed", "response": response}])


# exclusive: the fixture writes persistent-agent's settings into extensions.json
@exclusive
class FoldInsideATurnTests(Scenario):
    def test_the_next_turn_extends_the_request_a_mid_turn_fold_left(self) -> None:
        # The turn's third reply reports more input than foldTokens, so its
        # next step folds the turn's own message into a memory. A new message
        # must leave everything before the tail as it was: the next request
        # extends the last one, so the provider's count and cache carry over.
        steps = []
        measured = []

        def answer(request: dict[str, Any]) -> Reply:
            last = request["input"][-1]
            if last.get("role") == "user":
                steps.clear()
                with self.app.api(f"/sessions/{self.session}/context") as response:
                    measured.append(json.load(response)["compaction"])
            steps.append(request)
            n = len(self.requests())
            if len(steps) > 3:
                item = {
                    "type": "message",
                    "id": f"message-{n}",
                    "role": "assistant",
                    "status": "completed",
                    "content": [{"type": "output_text", "text": "done"}],
                }
                return responded(n, item, {"input_tokens": 5000, "output_tokens": 10})
            item = {
                "type": "function_call",
                "id": f"call-{n}",
                "call_id": f"call-{n}",
                "name": "python",
                "arguments": json.dumps({"code": "print('y' * 6000)"}),
                "status": "completed",
            }
            usage = {"input_tokens": 4000 * len(steps), "output_tokens": 10}
            return responded(n, item, usage)

        self.start(SETTINGS, answer=answer)
        self.select("persistent-agent")
        self.turn("first " + LONG)
        turn = [r for r in self.requests() if FORM not in last_user(r)]
        self.assertIn(
            "What do you remember from then?", json.dumps(conversation(turn[-1]))
        )
        self.turn("second")
        sent = [r for r in self.requests() if FORM not in last_user(r)]
        before, after = turn[-1]["input"], sent[len(turn)]["input"]
        self.assertEqual(after[: len(before)], before)
        self.assertEqual(measured[-1]["size"]["measured"]["source"], "reported_usage")


# exclusive: the fixture writes persistent-agent's settings into extensions.json
@exclusive
class ProviderCountTests(Scenario):
    def test_a_provisional_estimate_starts_no_fold_until_usage_is_reported(
        self,
    ) -> None:
        # No reply reports usage and the route has no count endpoint, so the
        # request is sized only by an estimate whose correction has learned
        # nothing. The history is far past foldTokens, but a guess starts no
        # fold. The first reply that reports usage lets the next request fold.
        usage: dict[str, Any] = {}

        def answer(_request: dict[str, Any]) -> Reply:
            return Reply("text", "answer", usage=usage.get("reported"))

        self.start(SETTINGS, answer=answer, reported=False)
        self.select("persistent-agent")
        for n in range(4):
            self.turn(f"prompt {n} " + LONG * 3)
        nodes = "SELECT COUNT(*) FROM lcm_compaction_node WHERE session=?"
        self.assertEqual(self.rows(nodes, self.session), [(0,)])
        with self.app.api(f"/sessions/{self.session}/context") as response:
            compaction = json.load(response)["compaction"]
        self.assertIn("provisional", compaction["source"])
        usage["reported"] = {"input_tokens": 12000, "output_tokens": 10}
        self.turn("reported")
        self.turn("folds now")
        self.assertGreater(self.rows(nodes, self.session)[0][0], 0)


class CodingLcmTests(Scenario):
    def test_notes_follow_the_stored_summaries(self) -> None:
        self.start()
        for n in range(3):
            self.turn(f"prompt {n} " + LONG)
        self.assertEqual(self.compact("coding-lcm")["state"], "compacted")
        self.turn("after the fold")
        sent = [content for _, content in contents(self.requests()[-1])]
        node = next(i for i, c in enumerate(sent) if "LCM summary node #" in c)
        notes = next(i for i, c in enumerate(sent) if "compaction notes" in c)
        self.assertLess(node, notes)


# exclusive: the test writes global defaults and restarts its daemon
@exclusive
class RenameTests(Scenario):
    def test_the_former_lcm_name_is_migrated(self) -> None:
        self.start()
        settings = json.loads((self.app.home / "extensions.json").read_text())
        settings.setdefault("enabled", {})["lcm"] = False
        settings["lcm"] = {"tailPercent": 30}
        (self.app.home / "extensions.json").write_text(json.dumps(settings))
        db = sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)
        try:
            db.execute(
                "INSERT INTO session_extensions(session,name,enabled) VALUES(?,?,1)",
                (self.session, "lcm"),
            )
            db.commit()
        finally:
            db.close()
        self.app.restart()
        migrated = json.loads((self.app.home / "extensions.json").read_text())
        self.assertNotIn("lcm", migrated)
        self.assertEqual(migrated["coding-lcm"], {"tailPercent": 30})
        self.assertEqual(migrated["enabled"].get("coding-lcm"), False)
        self.assertNotIn("lcm", migrated["enabled"])
        self.assertEqual(
            self.rows(
                (
                    "SELECT name FROM session_extensions WHERE session=? AND name LIKE "
                    "'%lcm'"
                ),
                self.session,
            ),
            [("coding-lcm",)],
        )
