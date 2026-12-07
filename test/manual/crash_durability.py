"""kill -9 the daemon at random points of a turn with tool calls in flight, restart it,
and check every API-acknowledged event is still there and the session goes on.

python3 test/manual/crash_durability.py [--runs 20]

An item is lost when its id is gone after the restart, changed when it is there
with different content. Resume time is from the restarted daemon answering to
the session going idle with the turn finished.
"""

import argparse
import json
import random
import sys
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "e2e"))
import harness
from harness import Albedo, Provider, python, text


def reply(request: dict[str, Any]) -> Any:
    messages = request.get("messages") or []
    last_user = max(
        (i for i, m in enumerate(messages) if m.get("role") == "user"), default=0
    )
    content = str(messages[last_user].get("content", "")) if messages else ""
    calls = sum(1 for m in messages[last_user:] if m.get("role") == "tool")
    if "crash turn" in content and calls < 3:
        return python(
            f"import asyncio\nprint('cell {calls} start', flush=True)\n"
            f"await asyncio.sleep({0.3 * calls})\nprint('cell {calls} done')"
        )
    return text("turn finished")


def items(app: Albedo, session: str) -> list[str]:
    """What the daemon has acknowledged: every history item, as JSON."""
    history = app.history(session)["items"]
    return [json.dumps(item, sort_keys=True) for item in history]


def key(item: str) -> str:
    data = json.loads(item)
    data.pop("elapsed_ms", None)
    return json.dumps(
        {
            k: data.get(k)
            for k in ("kind", "id", "seq", "content", "tool", "text")
            if k in data
        },
        sort_keys=True,
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=12)
    args = parser.parse_args()
    harness.snapshot_daemon()
    provider = Provider(reply)
    daemon = harness.Daemon("crash-durability")
    rng = random.Random(7)
    failures, resumes = [], []
    with harness.on_daemon(daemon), Albedo(provider) as app:
        for run in range(args.runs):
            # A session per run keeps its whole history on one page.
            session = app.session()
            app.prompt(session, "warm up").close()
            app.idle(session)
            app.prompt(session, f"crash turn {run}").close()
            time.sleep(rng.uniform(0.0, 1.2))
            seen = items(app, session)
            app.restart(crash=True)
            started = time.monotonic()
            app.idle(session, timeout=120)
            resumed = time.monotonic() - started
            now = {json.loads(item)["id"]: item for item in items(app, session)}
            lost = [item for item in seen if json.loads(item)["id"] not in now]
            changed = [
                (json.loads(item)["id"], item, now[json.loads(item)["id"]])
                for item in seen
                if json.loads(item)["id"] in now
                and key(item) != key(now[json.loads(item)["id"]])
            ]
            for ident, old, new in changed:
                print(
                    "CHANGED",
                    ident,
                    "\n  before:",
                    old[:600],
                    "\n  after: ",
                    new[:600],
                    flush=True,
                )
            if lost:
                failures.append((run, lost[:3]))
            history = app.history(session)["items"]
            finished = any("turn finished" in json.dumps(item) for item in history[-3:])
            resumes.append(round(resumed, 2))
            print(
                json.dumps(
                    {
                        "run": run,
                        "acknowledged": len(seen),
                        "lost": len(lost),
                        "changed": len(changed),
                        "resume_s": round(resumed, 2),
                        "turn_finished": finished,
                    }
                ),
                flush=True,
            )
            app.prompt(session, "after crash").close()
            app.idle(session)
    provider.close()
    print(
        "SUMMARY",
        json.dumps(
            {
                "runs": args.runs,
                "failures": failures,
                "resume_s_max": max(resumes),
                "resume_s_median": sorted(resumes)[len(resumes) // 2],
            }
        ),
    )
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
