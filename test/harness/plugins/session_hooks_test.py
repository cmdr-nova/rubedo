"""A session's own Python hooks in a real kernel, with no daemon.

The daemon keeps only a hook's source and posts a `session_hook` frame for each
step it runs one on; the kernel rebuilds the function, runs it, and answers
`hooks.answer` with the merged verdict, putting a PreCompact hook's question to
`hooks.ask`. A call a cell makes holds the kernel's loop until its hooks answer,
so the kernel runs the session's hooks on those calls itself. The defects: a
restarted kernel that cannot rebuild a hook, a question that never reaches the
host, a return value read wrongly, a hook that fails closed, a cell's write that
waits on a frame its own loop cannot serve, or a hook whose own write runs the
hook again. The daemon's waiting and the fold are tested in
extensions/hooks/e2e/hooks_test.py.
"""

import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import TracebackType
from typing import Self, cast

from kernel_owner_support import Kernel

# Non-expired hook deadline far in the future (2100-01-01T00:00:00Z).
FAR_FUTURE_DEADLINE_MS = 4_102_444_800_000


class Hooks:
    """A kernel with the hooks binding, the hooks the daemon saved, and the
    host calls it made."""

    def __init__(self) -> None:
        self.saved: list[dict[str, object]] = []
        self.calls: list[tuple[str, object]] = []

        def host(method: str, args: object) -> object:
            self.calls.append((method, args))
            given = cast("dict[str, object]", args)
            if method == "hooks.set":
                self.saved = [h for h in self.saved if h["name"] != given["name"]]
                self.saved.append(given)
                return given
            if method == "hooks.list":
                return self.saved
            if method == "hooks.ask":
                return f"REPLY TO {given['question']}"
            return {}

        self.kernel = Kernel(["run", "files", "hooks"], host=host)

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        _type: type[BaseException] | None,
        _error: BaseException | None,
        _traceback: TracebackType | None,
    ) -> None:
        self.kernel.close()

    def post(
        self, event: str, subject: str, given: dict[str, object], *hooks: object
    ) -> dict[str, object]:
        """The verdict the kernel answers for one frame, answering every other
        host call meanwhile, as a daemon does."""
        self.kernel.send(
            {
                "type": "event",
                "id": "frame-1",
                "name": "session_hook",
                "payload": {
                    "nonce": "n-1",
                    "event": event,
                    "subject": subject,
                    "input": json.dumps(given),
                    "hooks": list(hooks),
                    "bound_ms": 30_000,
                    "deadline_ms": FAR_FUTURE_DEADLINE_MS,
                },
            }
        )
        while True:
            frame = self.kernel.wait_for(lambda f: f["type"] == "call", timeout=15)
            self.kernel.answer(frame)
            if frame["method"] == "hooks.answer":
                answer = cast("dict[str, object]", frame["args"])
                assert answer["nonce"] == "n-1"
                return cast("dict[str, object]", answer["verdict"])


def hook(name: str, source: str, matcher: str = "") -> dict[str, object]:
    return {"name": name, "event": "", "matcher": matcher, "source": source}


def test_a_restarted_kernel_rebuilds_a_hook_that_asks_the_model() -> None:
    with Hooks() as hooks:
        # This kernel never set the hook: it has only the source the daemon
        # kept, which runs against names the session defined.
        done = hooks.kernel.execute("FOCUS = 'OPEN_TASK'")
        assert done["status"] == "ok", done
        source = (
            "async def fold(event):\n"
            "    reply = await event.ask('keep what? ' + event.strategy)\n"
            "    return FOCUS + ' ' + reply\n"
        )
        verdict = hooks.post(
            "PreCompact",
            "manual",
            {"strategy": "rolling", "trigger": "manual"},
            hook("fold", source, "^manual$"),
        )
        assert verdict["context"] == [
            "[PreCompact hook] OPEN_TASK REPLY TO keep what? rolling"
        ]
        assert verdict["notes"] == []
        # The daemon shows which hook runs before it asks the model.
        assert [method for method, _ in hooks.calls] == [
            "hooks.started",
            "hooks.ask",
            "hooks.answer",
        ]
        assert hooks.calls[0][1] == {"nonce": "n-1", "name": "fold"}


def test_each_hook_fails_open_alone_and_a_dict_is_a_verdict() -> None:
    with Hooks() as hooks:
        verdict = hooks.post(
            "Stop",
            "",
            {"last_assistant_message": "done"},
            hook("broken", "def broken(event):\n    raise ValueError('nope')\n"),
            hook("elsewhere", "def elsewhere(event):\n    return 'x'\n", "^never$"),
            hook(
                "hold",
                "def hold(event):\n"
                "    return {'decision': 'block', 'reason': event.event}\n",
            ),
            hook("quiet", "def quiet(event):\n    return None\n"),
        )
        assert verdict["block"] == "[Stop hook] Stop"
        assert verdict["context"] == []
        assert verdict["notes"] == ["Stop hook 'broken' failed open: nope"]
        # Only a fold's hooks are named to clients as they run.
        assert "hooks.started" not in [method for method, _ in hooks.calls]
        # Only PreCompact may ask the model.
        verdict = hooks.post(
            "Stop",
            "",
            {},
            hook("asks", "async def asks(event):\n    return await event.ask('?')\n"),
        )
        assert verdict["notes"] == [
            "Stop hook 'asks' failed open: only PreCompact hooks can ask the model"
        ]


def test_a_hook_gates_a_write_its_cell_makes() -> None:
    with Hooks() as hooks, TemporaryDirectory() as directory:
        # The guard writes too: that write must not run the guard again.
        done = hooks.kernel.execute(
            f"AUDIT = {str(Path(directory) / 'audit')!r}\n"
            "GUARDED = []\n"
            "def guard(event):\n"
            "    GUARDED.append(event.tool_input.file_path)\n"
            "    files.write(AUDIT, event.tool_input.file_path)\n"
            "    if 'SECRET' in event.tool_input.content:\n"
            "        return {'block': 'no secrets on disk'}\n"
            "await hooks.set('guard', 'PreToolUse', guard, matcher='^Write$')\n"
        )
        assert done["status"] == "ok", done
        leak, fine = Path(directory) / "leak", Path(directory) / "fine"
        done = hooks.kernel.execute(
            "try:\n"
            f"    files.write({str(leak)!r}, 'SECRET')\n"
            "except PermissionError as error:\n"
            "    print('REFUSED', error)\n"
            f"files.write({str(fine)!r}, 'ok')\n"
            "print('GUARDED', len(GUARDED))\n",
            timeout=10,
        )
        assert done["status"] == "ok", done
        assert "REFUSED blocked by a hook: no secrets on disk" in json.dumps(done)
        assert "GUARDED 2" in json.dumps(done)
        assert not leak.exists()
        assert fine.read_text() == "ok"
        assert (Path(directory) / "audit").read_text() == str(fine)
