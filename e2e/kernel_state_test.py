"""A restarted kernel gets back its helpers, not only its variables.

Saved state is written when an idle kernel is released and read when the next
turn opens a new one, so these scenarios run through the real daemon: the
restore path lives in the kernel and the notice in the daemon.
"""

import hashlib
import os
import pickle
import signal
import sqlite3
import subprocess
import sys
import unittest

from harness import alive, before_note, latest_user, turn_notes, wait_until
from harness import Albedo, Provider, exclusive, python, text

IDLE_SECONDS = 1
BIG_DEFINITION = "def big():\n    return '" + "x" * 40000 + "'\n"

DEFINE = (
    "import json\n"
    "import os.path\n"
    "import xml.dom\n"
    "def helper(x):\n    return x * 2\n"
    "class Box:\n    def __init__(self, v):\n        self.v = v\n"
    "boxed = Box(9)\n"
    "answer = 7\n"
    "double = lambda x: x * 2\n"
    "def rebound():\n    return 1\n"
    "if answer:\n    rebound = 5\n" + BIG_DEFINITION + "blob = bytes(9 * 1024 * 1024)\n"
)
FAIL = (
    "def survivor():\n    return 'alive'\n"
    "pass\n"
    "raise RuntimeError('boom')\n"
    "def never_ran():\n    return 'unreachable'\n"
)
RECALL = (
    "import __main__, pickle\n"
    "assert __main__.answer == 7 and not hasattr(__main__, 'ARCHIVES')\n"
    "assert pickle.loads(pickle.dumps(Box(11))).v == 11\n"
    "print('RESULT', helper(21), Box(3).v, boxed.v, json.dumps([1]), answer, rebound,\n"
    "      survivor(), os.path.basename('a/b'), xml.dom.__name__,\n"
    "      'big' in globals(), 'blob' in globals(), 'never_ran' in globals())\n"
    "print('LAMBDA', double(21))"
)


DECORATED = """def add(amount):
    def decorate(fn):
        return lambda: fn() + amount
    return decorate

def multiply(factor):
    def decorate(fn):
        return lambda: fn() * factor
    return decorate

def add_async(fn):
    async def wrapped():
        return await fn() + 100
    return wrapped

def mark(cls):
    cls.value += 100
    return cls

noise = '''unrelated
@not_a_decorator
'''
@(
    add(100)
)
# Keep stacked decorators in their original order.
@multiply(
    10
)
def decorated():
    return 7

@add_async
async def decorated_async():
    return 8

@mark
class Decorated:
    value = 9

print('DECORATED', decorated(), await decorated_async(), Decorated.value)
"""
RECALL_DECORATED = (
    "print('DECORATED', decorated(), await decorated_async(), Decorated.value)"
)


# exclusive: requires the daemon-wide idle-kernel timing knob
@exclusive
class KernelStateTests(unittest.TestCase):
    def setUp(self):
        self.cells = {
            "define": DEFINE,
            "fail": FAIL,
            "recall": RECALL,
            "decorated": DECORATED,
            "recall decorated": RECALL_DECORATED,
        }

        def script(request):
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt in self.cells:
                    return python(self.cells[prompt])
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(
            self.provider,
            protocol="responses",
            # A budget of 0 keeps the daemon pressed, whose release drops the
            # values too big to save; unpressed, the kernel would be kept.
            prepare=lambda app: app.env.update(
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS), ALBEDO_KERNEL_BUDGET_MB="0"
            ),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def state(self, session):
        return self.app.home / "kernels" / f"{session}.state"

    def turn(self, session, prompt):
        self.app.prompt(session, prompt).close()
        self.app.idle(session)

    def released(self, session):
        """Wait for the pressed sweep to stop the session's kernel."""
        with sqlite3.connect(self.app.home / "albedo.sqlite") as database:
            row = database.execute(
                "SELECT pid FROM kernel_links WHERE session=?", (session,)
            ).fetchone()
        # No row: the release already forgot the kernel.
        if row:
            wait_until(lambda: not alive(row[0]), 15, "the kernel was not released")
        self.assertTrue(self.state(session).exists())

    def outputs(self):
        return "".join(
            item.get("output", "")
            for item in self.provider.requests[-1]["request"]["input"]
        )

    @exclusive
    def test_helpers_classes_imports_and_failed_cells_survive_a_restart(self):
        session = self.app.session()
        self.turn(session, "define")
        self.released(session)
        self.turn(session, "fail")
        self.released(session)
        self.turn(session, "recall")
        output = self.outputs()
        # Dill keeps big() even though its source exceeds the definition cap.
        self.assertIn("RESULT 42 3 9 [1] 7 5 alive b xml.dom True False False", output)
        # Lambdas have no saved definition source to replay.
        self.assertIn("LAMBDA 42", output)
        # The second restore has no new losses to report.
        self.assertEqual(latest_user(self.provider.requests[-2]["request"]), "recall")

    def test_upgrade_recovers_source_and_preserves_the_original_after_checkpoint(self):
        self.cells.update(
            {
                "seed": (
                    "answer = 41\n"
                    "double = lambda x: x * 2\n"
                    "def increment(x):\n    return x + 1"
                ),
                "same minor": "print('SAME', double(21))",
                "recover": (
                    "import sys\n"
                    "print('RECOVER', sys.implementation.cache_tag, increment(answer), "
                    "'double' in globals())\n"
                    "new_answer = answer + 1"
                ),
                "next turn": "print('ALIVE', new_answer)",
            }
        )
        sessions = [self.app.session(), self.app.session()]
        for session in sessions:
            self.turn(session, "seed")
            self.released(session)
        self.turn(sessions[0], "same minor")
        self.assertIn("SAME 42", self.outputs())
        self.released(sessions[0])

        # Point the replacement daemon at a second Python to run this same
        # scenario across actual minors. Single-interpreter CI can still
        # exercise the stored-format boundary by changing the writer tag.
        replacement = os.environ.get("ALBEDO_TEST_UPGRADE_PYTHON")
        reader = replacement or os.environ.get("ALBEDO_KERNEL_PYTHON", sys.executable)
        tag = subprocess.check_output(
            [reader, "-c", "import sys; print(sys.implementation.cache_tag)"], text=True
        ).strip()
        originals = {}

        def upgrade(app):
            app.env["ALBEDO_KERNEL_PYTHON"] = reader
            app.env["ALBEDO_IDLE_SECONDS"] = "600"
            app.env["ALBEDO_KERNEL_BUDGET_MB"] = "1024"
            for i, session in enumerate(sessions):
                path = self.state(session)
                original = path.read_bytes()
                saved = pickle.loads(original)
                if replacement:
                    self.assertNotEqual(saved["writer_python"], tag)
                if i == 1:
                    del saved["writer_python"]
                    original = pickle.dumps(saved)
                elif not replacement:
                    saved["writer_python"] = "cpython-310"
                    original = pickle.dumps(saved)
                path.write_bytes(original)
                originals[session] = original

        self.app.restart(prepare=upgrade)
        for session in sessions:
            with self.subTest(session=session):
                self.turn(session, "recover")
                self.assertIn(f"RECOVER {tag} 42 False", self.outputs())
                notes = turn_notes(self.provider.requests[-1]["request"])
                self.assertIn("double", " ".join(notes))
                path = self.state(session)
                original = originals[session]
                wait_until(
                    lambda: path.read_bytes() != original,
                    15,
                    "resting kernel never checkpointed its recovered state",
                )
                checkpoint = pickle.loads(path.read_bytes())
                self.assertEqual(checkpoint["writer_python"], tag)
                self.assertIn("new_answer", checkpoint["names"])
                self.assertNotIn("double", checkpoint["names"])
                digest = hashlib.sha256(original).hexdigest()
                backup = path.with_name(path.name + ".originals") / f"{digest}.state"
                self.assertEqual(backup.read_bytes(), original)
                self.turn(session, "next turn")
                self.assertIn("ALIVE 42", self.outputs())

    def test_decorated_definitions_keep_behavior_after_release(self):
        session = self.app.session()
        self.turn(session, "decorated")
        self.assertIn(
            "DECORATED 170 108 109",
            self.provider.requests[-1]["request"]["input"][-1]["output"],
        )
        # A second release also exercises registration of replayed definitions.
        for _ in range(2):
            self.released(session)
            self.turn(session, "recall decorated")
            self.assertIn(
                "DECORATED 170 108 109",
                self.provider.requests[-1]["request"]["input"][-1]["output"],
            )


@exclusive
class KernelCheckpointTests(unittest.TestCase):
    def test_resting_kernel_checkpoints_state_before_release(self):
        def script(request):
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt == "remember":
                    return python("answer = 42")
                if prompt == "recall":
                    return python("print('GOT', answer)")
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_KERNEL_BUDGET_MB="1024"
            ),
        ) as app:
            session = app.session()
            app.prompt(session, "remember").close()
            app.idle(session)
            state_file = app.home / "kernels" / f"{session}.state"
            wait_until(state_file.exists, 15, "resting kernel never checkpointed state")
            with sqlite3.connect(app.home / "albedo.sqlite") as database:
                row = database.execute(
                    "SELECT pid FROM kernel_links WHERE session=?", (session,)
                ).fetchone()
            self.assertIsNotNone(row)
            self.assertTrue(alive(row[0]))
            os.kill(row[0], signal.SIGKILL)
            wait_until(lambda: not alive(row[0]), 10, "kernel did not die")
            app.prompt(session, "recall").close()
            app.idle(session)
            output = "".join(
                item.get("output", "")
                for item in provider.requests[-1]["request"]["input"]
            )
            self.assertIn("GOT 42", output)

    def test_cell_starting_during_resting_checkpoint_parks_instead_of_failing_busy(
        self,
    ):
        def script(request):
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt == "define slow":
                    return python(
                        "class SlowState:\n"
                        "    def __getstate__(self):\n"
                        "        import pathlib, time\n"
                        "        pathlib.Path('snap_started').write_text('1')\n"
                        "        time.sleep(2.0)\n"
                        "        return {}\n"
                        "slow = SlowState()\n"
                    )
                if prompt == "run while saving":
                    return python("print('CELL_RAN_OK')")
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_KERNEL_BUDGET_MB="1024"
            ),
        ) as app:
            session = app.session()
            app.prompt(session, "define slow").close()
            app.idle(session)
            wait_until(
                (app.workspace / "snap_started").exists,
                15,
                "resting checkpoint never started",
            )
            app.prompt(session, "run while saving").close()
            app.idle(session)
            output = "".join(
                item.get("output", "")
                for item in provider.requests[-1]["request"]["input"]
            )
            self.assertIn("CELL_RAN_OK", output)
            self.assertNotIn("already executing a cell", output)
