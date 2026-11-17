"""Measure the web client's memory and CPU in a UI review run.

    import sys; sys.path.insert(0, "test/manual/ux"); import kit, perf
    ui = await kit.start("perf-idle-001")
    try:
        await ui.load("boards-and-empty")
        await ui.open_chat("hello chat")
        print(await perf.memory(ui))
        print(await perf.cpu(ui, 20))
        await perf.snapshot(ui, "/tmp/albedo-web-perf/idle.heapsnapshot")
    finally:
        await ui.stop()

`python3 test/manual/ux/perf.py heap a.heapsnapshot [b.heapsnapshot]` lists
what holds a snapshot's memory, or what grew from a to b. It runs in its own
process because a parsed snapshot outgrows a kernel cell.

Numbers come from headless Chrome with a software GPU: compare runs with each
other, not with a person's browser.
"""

from __future__ import annotations

import asyncio
import collections
import json
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

PERFORMANCE = (
    "TaskDuration",
    "ScriptDuration",
    "LayoutDuration",
    "RecalcStyleDuration",
    "LayoutCount",
    "RecalcStyleCount",
)


async def metrics(ui: Any) -> dict[str, float]:
    await ui.page.cdp.send("Performance.enable", {})
    found = await ui.page.cdp.send("Performance.getMetrics", {})
    return {m["name"]: m["value"] for m in found["metrics"]}


async def processes(ui: Any) -> list[dict]:
    """Chrome's processes: type, pid and the CPU seconds each has used."""
    found = await ui.browser.cdp.send("SystemInfo.getProcessInfo", {})
    return found["processInfo"]


def footprint(pid: int) -> int | None:
    """What the task manager calls a process's memory footprint, in bytes
    (macOS footprint); resident memory where that tool is missing."""
    try:
        out = subprocess.run(
            ["footprint", "-p", str(pid)], capture_output=True, text=True, timeout=30
        ).stdout
    except FileNotFoundError:
        out = ""
    found = re.search(r"Footprint:\s+([\d.]+)\s+(KB|MB|GB)", out)
    if found:
        scale = {"KB": 1 << 10, "MB": 1 << 20, "GB": 1 << 30}[found.group(2)]
        return int(float(found.group(1)) * scale)
    rss = subprocess.run(
        ["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True
    ).stdout.strip()
    return int(rss) * 1024 if rss else None


async def renderer(ui: Any) -> int | None:
    """The pid of the renderer drawing the review page. CDP does not map
    pages to processes; the review page is the only one doing work, so it
    is the renderer that has used the most CPU."""
    found = [p for p in await processes(ui) if p["type"] == "renderer"]
    return max(found, key=lambda p: p["cpuTime"])["id"] if found else None


async def memory(ui: Any) -> dict[str, Any]:
    """Memory the page keeps after two forced collections."""
    cdp = ui.page.cdp
    for _ in range(2):
        await cdp.send("HeapProfiler.collectGarbage", {})
    heap = await cdp.send("Runtime.getHeapUsage", {})
    dom = await cdp.send("Memory.getDOMCounters", {})
    pid = await renderer(ui)
    return {
        "heap_used": heap["usedSize"],
        "heap_total": heap["totalSize"],
        "nodes": dom["nodes"],
        "listeners": dom["jsEventListeners"],
        "documents": dom["documents"],
        "renderer_footprint": footprint(pid) if pid else None,
    }


async def cpu(ui: Any, seconds: float) -> dict[str, Any]:
    """CPU each Chrome process used over the next seconds, as a percentage of
    one core, and the page's main-thread work in that window."""
    before, used = await metrics(ui), await processes(ui)
    start = time.monotonic()
    await asyncio.sleep(seconds)
    after, now = await metrics(ui), await processes(ui)
    elapsed = time.monotonic() - start
    spent: collections.Counter[str] = collections.Counter()
    for p in now:
        spent[p["type"]] += p["cpuTime"]
    for p in used:
        spent[p["type"]] -= p["cpuTime"]
    result: dict[str, Any] = {
        f"cpu_{kind}": round(100 * seconds_ / elapsed, 2)
        for kind, seconds_ in spent.items()
    }
    result.update({k: round(after[k] - before.get(k, 0), 4) for k in PERFORMANCE})
    result["seconds"] = round(elapsed, 2)
    return result


async def profile(ui: Any, seconds: float, path: str | Path) -> list[tuple[str, float]]:
    """Sample the page's JS for seconds, save the .cpuprofile (DevTools opens
    it) and return the functions that took the most self time, in ms."""
    cdp = ui.page.cdp
    await cdp.send("Profiler.enable", {})
    await cdp.send("Profiler.setSamplingInterval", {"interval": 200})
    await cdp.send("Profiler.start", {})
    await asyncio.sleep(seconds)
    found = (await cdp.send("Profiler.stop", {}))["profile"]
    Path(path).write_text(json.dumps(found))
    return hot(found)


def hot(found: dict, count: int = 20) -> list[tuple[str, float]]:
    nodes = {n["id"]: n["callFrame"] for n in found["nodes"]}
    spent: collections.Counter[str] = collections.Counter()
    for sample, delta in zip(found["samples"], found["timeDeltas"]):
        frame = nodes[sample]
        where = frame["url"].rsplit("/", 1)[-1]
        name = frame["functionName"] or "(anonymous)"
        spent[f"{name} {where}:{frame['lineNumber'] + 1}" if where else name] += delta
    return [(k, round(v / 1000, 1)) for k, v in spent.most_common(count)]


async def snapshot(ui: Any, path: str | Path) -> Path:
    """Write a heap snapshot to path after a forced collection. The chunks go
    straight to the file, so the kernel never holds the whole snapshot."""
    from albedo_plugins.browser.errors import WaitTimeout

    cdp, path = ui.page.cdp, Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    await cdp.send("HeapProfiler.enable", {})
    await cdp.send("HeapProfiler.collectGarbage", {})
    chunks = cdp.connection.subscribe(
        "HeapProfiler.addHeapSnapshotChunk",
        cdp.session_id,
        capacity=1 << 20,
        max_bytes=1 << 30,
    )
    try:
        with path.open("w") as out:
            taking = asyncio.ensure_future(
                cdp.send("HeapProfiler.takeHeapSnapshot", {"reportProgress": False})
            )
            while not taking.done() or not chunks._queue.empty():
                try:
                    out.write((await chunks.next(timeout=1))["chunk"])
                except WaitTimeout:
                    continue
            await taking
    finally:
        chunks.close()
    return path


async def without_accessibility(ui: Any) -> None:
    """Turn off the accessibility tree the browser binding enables on every
    page, and reload. Blink keeps AX objects for removed nodes while it is on,
    which a person's browser only does with an accessibility client running."""
    for state in ui.page._sessions.values():
        await state.cdp.send("Accessibility.disable", {})
    await ui.reload()


async def breakdown(
    ui: Any, path: str | Path, pid: int | None = None
) -> dict[str, int]:
    """The review page renderer's memory by allocator (v8, blink_gc,
    partition_alloc, malloc, skia, cc, font_caches, ...), from one detailed
    memory-infra dump. The trace is saved at path for chrome://tracing."""
    cdp, path = ui.browser.cdp, Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    pid = pid or await renderer(ui)
    done = cdp.connection.subscribe(
        "Tracing.tracingComplete", cdp.session_id, capacity=4, max_bytes=1 << 16
    )
    try:
        await cdp.send(
            "Tracing.start",
            {
                "traceConfig": {
                    "includedCategories": ["disabled-by-default-memory-infra"],
                    "excludedCategories": ["*"],
                    "memoryDumpConfig": {"triggers": []},
                },
                "transferMode": "ReturnAsStream",
            },
        )
        await cdp.send("Tracing.requestMemoryDump", {"levelOfDetail": "detailed"})
        await cdp.send("Tracing.end", {})
        stream = (await done.next(timeout=60))["stream"]
    finally:
        done.close()
    with path.open("w") as out:
        while True:
            chunk = await cdp.send("IO.read", {"handle": stream, "size": 1 << 20})
            out.write(chunk["data"])
            if chunk.get("eof"):
                break
    await cdp.send("IO.close", {"handle": stream})
    trace = json.loads(path.read_text())
    events = trace["traceEvents"] if isinstance(trace, dict) else trace
    sizes: dict[str, int] = {}
    for event in events:
        if event.get("ph") != "v" or event.get("pid") != pid:
            continue
        for name, entry in event["args"]["dumps"].get("allocators", {}).items():
            if name.count("/") > 1:
                continue
            size = entry.get("attrs", {}).get("size")
            if size:
                sizes[name] = int(size["value"], 16)
    return dict(sorted(sizes.items(), key=lambda kv: -kv[1]))


# The rest runs as its own process: python3 perf.py heap a [b]


def classes(path: Path) -> dict[str, list[int]]:
    """Self size and count per constructor or kind in a heap snapshot."""
    data = json.loads(path.read_text())
    meta = data["snapshot"]["meta"]
    fields = meta["node_fields"]
    types = meta["node_types"][0]
    width = len(fields)
    at_type, at_name, at_size = (
        fields.index("type"),
        fields.index("name"),
        fields.index("self_size"),
    )
    strings, nodes = data["strings"], data["nodes"]
    found: dict[str, list[int]] = collections.defaultdict(lambda: [0, 0])
    for i in range(0, len(nodes), width):
        kind = types[nodes[i + at_type]]
        name = strings[nodes[i + at_name]]
        if kind in ("object", "closure", "native"):
            key = f"{name} ({kind})" if kind != "object" else name
        else:
            key = f"({kind})"
        entry = found[key]
        entry[0] += nodes[i + at_size]
        entry[1] += 1
    return dict(found)


def heap(paths: list[str], count: int = 40) -> None:
    first = classes(Path(paths[0]))
    if len(paths) == 1:
        total = sum(size for size, _ in first.values())
        print(f"{total / 1e6:.1f} MB self size in {Path(paths[0]).name}")
        for key, (size, n) in sorted(first.items(), key=lambda kv: -kv[1][0])[:count]:
            print(f"{size / 1e3:10.0f} KB {n:8d}  {key[:100]}")
        return
    second = classes(Path(paths[1]))
    grew = {
        key: (size - first.get(key, [0, 0])[0], n - first.get(key, [0, 0])[1])
        for key, (size, n) in second.items()
    }
    total = sum(d for d, _ in grew.values())
    print(f"{total / 1e6:+.2f} MB self size from {paths[0]} to {paths[1]}")
    for key, (size, n) in sorted(grew.items(), key=lambda kv: -abs(kv[1][0]))[:count]:
        print(f"{size / 1e3:+10.0f} KB {n:+8d}  {key[:100]}")


if __name__ == "__main__":
    if len(sys.argv) in (3, 4) and sys.argv[1] == "heap":
        heap(sys.argv[2:])
    else:
        raise SystemExit("usage: perf.py heap a.heapsnapshot [b.heapsnapshot]")
