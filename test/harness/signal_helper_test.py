"""The daemon's one long-lived signal helper answers concurrent stop requests.

A stop that starts a fresh Python interpreter costs 0.1 s on an idle machine and
over 0.8 s on a loaded one, and the daemon waits a fixed 4 s for it. The helper
(`albedo_signal.py --serve`) is started once; these checks need real child
process groups and one real helper process, which only a controlled test can
arrange without daemon timing.
"""

import contextlib
import json
import signal
import subprocess
import sys
from pathlib import Path
from typing import Any, Self

ROOT = Path(__file__).resolve().parents[2]
HELPER = str(ROOT / "python" / "albedo_signal.py")
SLEEPER = "import time\nwhile True: time.sleep(1)"


class Helper:
    """The signal helper serving on a pipe, ready."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            self.helper = subprocess.Popen(  # noqa: S603
                [sys.executable, "-u", HELPER, "--serve"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                text=True,
            )
            assert self.helper.stdin is not None and self.helper.stdout is not None
            self.stdin, self.stdout = self.helper.stdin, self.helper.stdout
            self.stack.callback(self.finish)
            assert json.loads(self.stdout.readline()) == {"ready": True}
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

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


def test_concurrent_stops_are_answered_by_the_same_helper() -> None:
    with Helper() as case:
        children = [
            subprocess.Popen(  # noqa: S603
                [sys.executable, "-c", SLEEPER], start_new_session=True
            )
            for _ in range(8)
        ]
        case.stack.callback(lambda: [c.kill() for c in children])
        for index, child in enumerate(children):
            target = {"pid": child.pid, "pgid": child.pid, "label": f"k{index}"}
            case.ask(index, {"targets": [target], "term_ms": 250, "kill_ms": 1000})
        answers = case.answers(len(children))
        assert sorted(answers) == list(range(8))
        for index, child in enumerate(children):
            ending = answers[index]["targets"][0]
            assert answers[index]["ok"], answers[index]
            assert ending["gone"], ending
            assert ending["label"] == f"k{index}"
            assert child.wait(5) == -signal.SIGTERM
        assert case.helper.poll() is None, "the helper ended after its first stops"


def test_a_bad_request_is_answered_and_the_helper_keeps_serving() -> None:
    with Helper() as case:
        case.ask(1, {"targets": "not a list"})
        case.ask(2, {"targets": [{"pid": 999999, "label": "gone"}]})
        answers = case.answers(2)
        assert not answers[1]["ok"]
        assert answers[2]["ok"], answers[2]


def test_the_helper_exits_when_its_input_closes() -> None:
    with Helper() as case:
        case.stdin.close()
        assert case.helper.wait(10) == 0
