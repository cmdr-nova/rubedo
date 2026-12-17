"""Check cua.spaces against a real computer's cua-spacesd.

    CUA_ENV_TOKEN=<token> python3 test/manual/live/cua_spaces_live.py 100.64.0.16:3211
    CUA_SPACE_TOKEN=<space token> ... --space fast-deer --port 57355
    ... --lifecycle

Without flags it lists the computer and its Spaces. `--space` runs commands, copies
a file under /tmp (removed afterwards) and saves a screenshot of an existing
Space reached through the computer's tunnel. `--lifecycle` creates a small
throwaway Space on the computer, drives it, stops, starts and deletes it. Name
the computer explicitly: a create runs where its spacesd runs.
"""

import argparse
import asyncio
import os
import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
from albedo_layout import ROOT

sys.path.insert(0, str(ROOT.parent / "test"))
from albedo_plugins import cua_spaces as spaces
from albedo_plugins.cua import cua
from wait import Stopwatch


async def drive(space: Any, label: str) -> None:
    print(label, "exec", await space.exec("uname", "-sr"))
    blob = os.urandom(4096)
    await space.upload(blob, "/tmp/cua-spaces-live/blob.bin")
    print(
        label,
        "copy round trip",
        await space.download("/tmp/cua-spaces-live/blob.bin") == blob,
    )
    print(
        label,
        "cleanup",
        (await space.exec("rm", "-rf", "/tmp/cua-spaces-live")).exit_code,
    )
    shot = await space.screenshot()
    path = Path(f"/tmp/cua-spaces-live-{label}.png")
    await asyncio.to_thread(path.write_bytes, shot)
    print(label, "screenshot", repr(shot), path)


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("computer", help="host:port of the computer's cua-spacesd")
    parser.add_argument("--space", help="an existing Space to drive")
    parser.add_argument("--port", type=int, help="its spacesd port on the computer")
    parser.add_argument("--lifecycle", action="store_true")
    args = parser.parse_args()

    computer = cua.spaces.computer(args.computer)
    caps = await computer.caps()
    assert isinstance(caps, dict)
    print("computer", caps["hostname"], caps["version"], caps["os"]["pretty_name"])
    print("spaces", [space["name"] for space in await computer.spaces()])
    if args.space:
        token = os.environ["CUA_SPACE_TOKEN"]
        await drive(computer.space(args.space, port=args.port, token=token), args.space)
    if args.lifecycle:
        timer = Stopwatch()
        box = await computer.create(
            f"cua-live-{os.urandom(3).hex()}", cpus=1, memory_mb=1024
        )
        print("created", box.id, f"{timer.elapsed():.1f}s")
        try:
            await drive(box, "throwaway")
            click = await box.click(10, 10)
            assert isinstance(click, dict)
            print("click", click.report)
            typed = await box.type_text("x")
            assert isinstance(typed, dict)
            print("type", typed.report)
            print("stop", await box.stop())
            print("start", await box.start())
        finally:
            print("remove", await box.remove())
    await spaces.close_all()


asyncio.run(main())
