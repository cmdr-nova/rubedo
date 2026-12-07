"""A turn's worker reads its own history after the turn's opening commit.

The session no longer hands the worker a projected copy: the worker reads the
transcript through the boundary that commit returned. Inputs that joined the
turn just before it opened, and rows committed before them, must all reach the
turn's first request, once each.
"""

import json
import unittest
from typing import Any
from urllib.parse import urlencode

from harness import Albedo, Provider, Reply, cell_output, conversation, python, text


class TurnHistoryTests(unittest.TestCase):
    def test_inputs_queued_before_the_turn_are_in_its_first_request(self) -> None:
        requests = []
        provider = Provider(lambda request: requests.append(request) or text("noted"))
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "first-turn-7731").close()
            app.idle(session)
            # A note never starts a turn: it waits, then rides ahead of the
            # next message in that turn's opening commit.
            query = urlencode({"workspace": str(app.workspace)})
            with app.api(
                f"/extensions/work/items?{query}",
                {"title": "queued-note-5520", "notify_session_id": session},
                method="POST",
            ) as response:
                notification = json.load(response)["notification"]
            self.assertEqual(notification["state"], "queued", notification)
            self.assertEqual(len(requests), 1)
            app.prompt(session, "second-turn-9183").close()
            app.idle(session)
            self.assertEqual(len(requests), 2)
            sent = json.dumps(conversation(requests[1]))
            for marker in ("first-turn-7731", "queued-note-5520", "second-turn-9183"):
                self.assertEqual(sent.count(marker), 1, (marker, sent))
            self.assertLess(
                sent.index("first-turn-7731"), sent.index("queued-note-5520")
            )
            self.assertLess(
                sent.index("queued-note-5520"), sent.index("second-turn-9183")
            )

    def test_a_turn_after_a_rewind_pairs_every_call_with_its_output(self) -> None:
        requests = []

        def script(request: dict[str, Any]) -> Reply:
            requests.append(request)
            outputs = [
                i for i in request["input"] if i.get("type") == "function_call_output"
            ]
            asked = json.dumps(request["input"][-1])
            if "run-a-cell-2207" in asked and not outputs:
                return python("print('cell-out-6612')")
            return text("done")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            for prompt in ("run-a-cell-2207", "second-3390", "third-8841"):
                app.prompt(session, prompt).close()
                app.idle(session)
            with app.api(f"/sessions/{session}/history?view=checkpoints") as response:
                items = json.load(response)["items"]
            checkpoint = next(
                item["checkpoint_id"]
                for item in items
                if item["preview"]["text"] == "third-8841"
            )
            with app.api(
                f"/sessions/{session}/rewind",
                {"checkpoint_id": checkpoint},
                method="POST",
            ) as response:
                json.load(response)
            sent_before = len(requests)
            app.prompt(session, "fourth-5150").close()
            app.idle(session)
            first = requests[sent_before]["input"]
            tool_items = [
                i
                for i in first
                if i.get("type") in ("function_call", "function_call_output")
            ]
            self.assertEqual(
                [i["type"] for i in tool_items],
                ["function_call", "function_call_output"],
                first,
            )
            call, output = tool_items
            self.assertEqual(call["call_id"], output["call_id"])
            self.assertEqual(cell_output(output["output"]), "cell-out-6612\n")
            sent = json.dumps(first)
            self.assertNotIn("interrupted, no output", sent)
            self.assertNotIn("third-8841", sent)
            self.assertEqual(sent.count("fourth-5150"), 1)


if __name__ == "__main__":
    unittest.main()
