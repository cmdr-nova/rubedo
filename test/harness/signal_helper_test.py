"""The daemon's one long-lived signal helper answers concurrent stop requests.

A stop that starts a fresh Python interpreter costs 0.1 s on an idle machine and
over 0.8 s on a loaded one, and the daemon waits a fixed 4 s for it. The helper
(`albedo_signal.py --serve`) is started once; these checks need real child
process groups and one real helper process, which only a controlled test can
arrange without daemon timing.
"""

import json
import os
import signal
import subprocess
import sys
import unittest
from typing import Any

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HELPER = os.path.join(ROOT, "python", "albedo_signal.py")
SLEEPER = "import time\nwhile True: time.sleep(1)"


class SignalHelperTests(unittest.TestCase):
    def setUp(self) -> None:
        self.helper = subprocess.Popen(
            [sys.executable, "-u", HELPER, "--serve"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
        assert self.helper.stdin is not None and self.helper.stdout is not None
        self.stdin, self.stdout = self.helper.stdin, self.helper.stdout
        self.addCleanup(self.finish)
        self.assertEqual(json.loads(self.stdout.readline()), {"ready": True})

    def finish(self) -> None:
        if self.helper.poll() is None:
            self.helper.kill()
        self.helper.wait()
        self.stdout.close()
        if not self.stdin.closed:
            self.stdin.close()

    def ask(self, identity: Any, request: dict[str, Any]) -> None:
        line = json.dumps({"id": identity, "request": request}) + "\n"
        self.stdin.write(line)
        self.stdin.flush()

    def answers(self, count: int) -> dict[Any, Any]:
        return {
            reply["id"]: reply["answer"]
            for reply in (json.loads(self.stdout.readline()) for _ in range(count))
        }

    def test_concurrent_stops_are_answered_by_the_same_helper(self) -> None:
        children = [
            subprocess.Popen([sys.executable, "-c", SLEEPER], start_new_session=True)
            for _ in range(8)
        ]
        self.addCleanup(lambda: [c.kill() for c in children])
        for index, child in enumerate(children):
            target = {"pid": child.pid, "pgid": child.pid, "label": f"k{index}"}
            self.ask(index, {"targets": [target], "term_ms": 250, "kill_ms": 1000})
        answers = self.answers(len(children))
        self.assertEqual(sorted(answers), list(range(8)))
        for index, child in enumerate(children):
            ending = answers[index]["targets"][0]
            self.assertTrue(answers[index]["ok"], answers[index])
            self.assertTrue(ending["gone"], ending)
            self.assertEqual(ending["label"], f"k{index}")
            self.assertEqual(child.wait(5), -signal.SIGTERM)
        self.assertIsNone(self.helper.poll(), "the helper ended after its first stops")

    def test_a_bad_request_is_answered_and_the_helper_keeps_serving(self) -> None:
        self.ask(1, {"targets": "not a list"})
        self.ask(2, {"targets": [{"pid": 999999, "label": "gone"}]})
        answers = self.answers(2)
        self.assertFalse(answers[1]["ok"])
        self.assertTrue(answers[2]["ok"], answers[2])

    def test_the_helper_exits_when_its_input_closes(self) -> None:
        self.stdin.close()
        self.assertEqual(self.helper.wait(10), 0)


if __name__ == "__main__":
    unittest.main()
