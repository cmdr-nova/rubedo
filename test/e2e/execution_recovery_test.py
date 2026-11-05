"""Cancellation releases execution workers and long tool turns complete."""

from concurrent.futures import ThreadPoolExecutor
import json
import time
import unittest

from harness import Albedo, Provider, exclusive, prompt_text, python, text, wait_until
from stream_support import StreamProbe

from integration_support import IntegrationScenario


class CutOffCallTests(unittest.TestCase):
    # exclusive: crashes the daemon
    @exclusive
    def test_a_call_a_crash_cut_off_is_answered_by_its_kernel_after_older_turns(self):
        def reply(request):
            messages = request["messages"]
            if messages[-1].get("role") != "user" or not prompt_text(request):
                return text("done")
            prompt = prompt_text(request)
            if prompt.startswith("earlier"):
                return python(f"print({prompt!r})")
            if prompt == "cut":
                return python(
                    "import asyncio, pathlib\npathlib.Path('started').write_text('')\n"
                    "await asyncio.sleep(3)"
                )
            return text("after")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            for index in range(2):
                app.prompt(session, f"earlier {index}").close()
                app.idle(session)
            app.prompt(session, "cut").close()
            wait_until((app.workspace / "started").exists, 30, "the cell never started")
            app.restart(crash=True)
            start = len(provider.requests)
            app.prompt(session, "after").close()
            app.idle(session, timeout=60)
            outputs = [
                str(message.get("content"))
                for record in provider.requests[start:]
                for message in record["request"]["messages"]
                if message.get("role") == "tool"
            ]
            # The kernel answers for the cell (with its id); a call nobody
            # recovered would carry the request's stand-in instead.
            self.assertIn('"cell_id"', outputs[-1], outputs)


class ExecutionRecoveryTests(IntegrationScenario):
    # exclusive: enables the existing native inspection seam
    @exclusive
    def test_interrupt_before_first_token_stops_worker_without_killing_it(self):
        for protocol in ("responses", "chat_completions"):
            with self.subTest(protocol=protocol):
                app = self.app_for(
                    protocol, prepare=lambda app: app.env.update(ALBEDO_INSPECT="1")
                )
                session = app.session()
                start = len(self.provider.requests)
                with app.prompt(session, "no first token") as response:
                    input_id = json.load(response)["id"]
                self.wait_for_request(start)
                captured = self.read(app, f"/sessions/{session}?tail=0")
                probe = StreamProbe(app)
                ready = app.workspace / f"monitor-{protocol}"
                arguments = (
                    "["
                    + ",".join(
                        "<<" + json.dumps(value) + ">>"
                        for value in [session, captured["status"]["run_id"], str(ready)]
                    )
                    + "]"
                )
                with ThreadPoolExecutor(max_workers=1) as pool:
                    exited = pool.submit(probe.call, "worker_exit_json", arguments)
                    deadline = time.monotonic() + 30
                    while not ready.exists() and time.monotonic() < deadline:
                        time.sleep(0.01)
                    self.assertTrue(ready.exists(), "worker monitor was not installed")
                    app.api(
                        f"/sessions/{session}/interrupt",
                        {
                            "run_id": captured["status"]["run_id"],
                            "through_input_order": captured["input_order"],
                        },
                    ).close()
                    self.assertEqual(exited.result(timeout=40), {"reason": "normal"})
                app.idle(session)
                receipt = self.read(app, f"/sessions/{session}/inputs/{input_id}")
                self.assertEqual(receipt["turn"]["state"], "interrupted")
                # The interrupted session takes a new turn and commits it.
                self.send(app, session, "continue from branch")
                self.assertTrue(
                    any(
                        e["kind"] == "assistant" and self.entry_text(e) == "finished"
                        for e in self.history(app, session)
                    )
                )

    def test_more_than_hundred_tool_turns_complete(self):
        for protocol in ("responses", "chat_completions"):
            with self.subTest(protocol=protocol):
                app = self.app_for(protocol)
                session = app.session()
                start = len(self.provider.requests)
                self.send(app, session, "continue for over 100 turns")
                self.assertEqual(len(self.records(start)), 106)
                events = self.history(app, session)
                self.assertEqual(sum(e["kind"] == "tool_result" for e in events), 105)
                self.assertTrue(
                    any(
                        e["kind"] == "assistant" and self.entry_text(e) == "finished"
                        for e in events
                    )
                )
