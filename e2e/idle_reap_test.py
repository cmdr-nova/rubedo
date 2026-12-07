"""An idle kernel is released to disk and restored for the next turn.

The release ends the kernel process and the restore boots another from the
saved state, so only a real daemon with real kernels shows both. What a
snapshot keeps is the kernel's own and is checked with no daemon in
test/harness/kernel_snapshot_test.py; which saved files expire is
apps/albedo/test/albedo/lifecycle/expiry_test.gleam.

A lossless restore must also leave the provider request as it was: every
request carries the tools and system prompt, and if any of it came from the
live kernel, a release followed by a restore would change the bytes and the
provider would read no cache on every resumed turn.
"""

import json
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    before_note,
    exclusive,
    latest_user,
    python,
    system_prompt,
    text,
)

# Short enough that the test waits seconds, long enough to outlast a turn.
IDLE_SECONDS = 2


def kernels(home: Path) -> list[int]:
    """Pids of the kernels whose run directory is under this daemon's home."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if "albedo_kernel.py" in line and f"{home}/run/" in line
    ]


# exclusive: changes the daemon idle timeout and counts all its kernels
@exclusive
class IdleReapTests(unittest.TestCase):
    def test_a_released_kernel_restores_its_state_and_the_request_extends(
        self,
    ) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        modules = directory.name
        (Path(modules) / "reap_helper.py").write_text("VALUE = 'helper'\n")

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt == "remember handles":
                    return python(
                        "import sys, json\n"
                        f"sys.path.insert(0, {modules!r})\n"
                        "import reap_helper\n"
                        "codec = json\n"
                        "done = run('true')\n"
                        "await done"
                    )
                if prompt == "recall handles":
                    return python(
                        "print('handles', reap_helper.VALUE, codec.dumps([1]), "
                        "done.exit_code, done.command, type(done).__name__)"
                    )
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="100",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
            ),
        ) as app:
            existing = set(kernels(app.home))
            session = app.session()
            app.prompt(session, "remember handles").close()
            app.idle(session)
            before = len(provider.requests)
            deadline = time.monotonic() + IDLE_SECONDS * 4
            while time.monotonic() < deadline and set(kernels(app.home)) - existing:
                time.sleep(0.1)
            self.assertEqual(set(kernels(app.home)) - existing, set())
            self.assertTrue((app.home / "kernels" / f"{session}.state").exists())

            app.prompt(session, "recall handles").close()
            app.idle(session)
            requests = [item["request"] for item in provider.requests]
            # A lossless restore adds no note to the turn.
            self.assertEqual(latest_user(requests[before]), "recall handles")
            outputs = [item.get("output", "") for item in requests[-1]["input"]]
            self.assertTrue(
                any("handles helper [1] 0 true Job" in output for output in outputs),
                outputs,
            )
            last_before, first_after = requests[before - 1], requests[before]
            self.assertEqual(first_after["tools"], last_before["tools"])
            self.assertEqual(system_prompt(first_after), system_prompt(last_before))
            prefix = last_before["input"]
            self.assertEqual(
                json.dumps(first_after["input"][: len(prefix)], sort_keys=True),
                json.dumps(prefix, sort_keys=True),
                "history before the release changed",
            )


if __name__ == "__main__":
    unittest.main()
