"""Measure the web client's memory, counts, traces and CPU in a UI review run.

    import sys; sys.path.insert(0, "test/manual/ux"); import perf
from wait import Stopwatch
    ui = await perf.start("perf-idle-001")
    try:
        await ui.load("dense")
        print(await perf.counts(ui))
        print(await perf.memory(ui))
    finally:
        await ui.stop()

Subcommands (run in their own process):
- `python3 test/manual/ux/perf.py heap a.heapsnapshot [b.heapsnapshot]` lists
  what holds a snapshot's memory, or what grew from a to b.
- `python3 test/manual/ux/perf.py check [--base PATH] [--dist PATH] [--out PATH]`
  runs the count-based web performance and wheel-scroll gate against a seeded base,
  then checks the chat's rows while replies arrive.

Numbers come from headless Chrome with a software GPU: compare runs with each
other, not with a person's browser.
"""

import argparse
import asyncio
import collections
import contextlib
import importlib
import json
import os
import re
import statistics
import sys
import tempfile
from collections.abc import Awaitable, Callable, Mapping, Sequence
from pathlib import Path
from typing import Any, TextIO

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc
from manual.bench.timing import Stopwatch, await_window

PERFORMANCE = (
    "TaskDuration",
    "ScriptDuration",
    "LayoutDuration",
    "RecalcStyleDuration",
    "LayoutCount",
    "RecalcStyleCount",
)

TRACE_CATEGORIES = (
    "devtools.timeline",
    "disabled-by-default-devtools.timeline",
    "disabled-by-default-devtools.timeline.frame",
    "toplevel",
    "blink",
    "cc",
    "viz",
    "gpu",
)

FONT_COMBOS_JS = """() => {
  const seen = new Set();
  const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  let node;
  while ((node = walk.nextNode())) {
    if (!node.data.trim()) continue;
    const el = node.parentElement;
    if (
      !el
      || !el.checkVisibility({ checkVisibilityCSS: true })
      || el.closest('.window-parking')
    ) continue;
    const cs = getComputedStyle(el);
    const fam = cs.fontFamily.split(',')[0].trim().replace(/['"]/g, '');
    seen.add(`${fam}|${cs.fontSize}|${cs.fontWeight}|${cs.fontStyle}`);
  }
  return [...seen].sort();
}"""

ANIMATIONS_JS = """() => document.getAnimations({ subtree: true }).filter((a) => {
  const timing = a.effect?.getComputedTiming?.() ?? {};
  return a.playState === 'running' && timing.iterations === Infinity;
}).map((a) => {
  const el = a.effect?.target instanceof Element ? a.effect.target : null;
  const cls = el?.className ? String(el.className).trim().split(/\s+/)[0] : '';
  const where = el ? el.tagName.toLowerCase() + (cls ? '.' + cls : '') : '?';
  return `${a.animationName || a.id || 'animation'}@${where}`;
})"""

WHEEL_TRACE_JS = """(id) => {
  const slot = document.querySelector(`.window-slot[data-id="${CSS.escape(id)}"]`);
  const scroller = slot?.querySelector('.scroller');
  if (!scroller) throw new Error(`no .scroller in window ${id}`);
  window.__albedoWheelFrames = [];
  window.__albedoWheelStop = false;
  const t0 = performance.now();
  const tick = () => {
    const rows = [...scroller.querySelectorAll('[data-index]')];
    const indices = rows.map((r) => Number(r.dataset.index));
    window.__albedoWheelFrames.push([
      Math.round(performance.now() - t0),
      Math.round(scroller.scrollTop),
      Math.round(scroller.scrollHeight),
      Math.round(scroller.clientHeight),
      indices.length ? Math.min(...indices) : -1,
      indices.length ? Math.max(...indices) : -1,
    ]);
    if (!window.__albedoWheelStop && window.__albedoWheelFrames.length < 600) {
      requestAnimationFrame(tick);
    }
  };
  requestAnimationFrame(tick);
  const r = scroller.getBoundingClientRect();
  return {
    center: [r.left + r.width / 2, r.top + r.height / 2],
    initial: [
      Math.round(scroller.scrollTop),
      Math.round(scroller.scrollHeight),
      Math.round(scroller.clientHeight),
    ],
  };
}"""

# Medians measured on the seeded scenarios, plus headroom.
# DOM, listener, heap, and font-combo ceilings live on `dense` (which holds
# chats, terminals, and multiple windows); the other scenarios check idle work
# rates and scroll stability.
DEFAULT_BUDGETS: dict[str, dict[str, tuple[str, float]]] = {
    "huge_chat": {
        "raf_per_s": ("max", 2.0),
        "layouts_per_s": ("max", 2.0),
        "recalcs_per_s": ("max", 2.0),
    },
    "huge_chat_wheel": {
        "oscillating_frames": ("max", 0),
        "snap_backs": ("max", 0),
        "grew_distance": ("min", 1200),
    },
    "terminal_focused": {
        "raf_per_s": ("max", 4.0),
        "frames_per_s": ("max", 8.0),
        "layouts_per_s": ("max", 2.0),
        "recalcs_per_s": ("max", 4.0),
    },
    "terminal_unfocused": {
        "raf_per_s": ("max", 2.0),
        "frames_per_s": ("max", 2.0),
        "layouts_per_s": ("max", 2.0),
        "recalcs_per_s": ("max", 2.0),
    },
    "dense": {
        "raf_per_s": ("max", 2.0),
        "layouts_per_s": ("max", 2.0),
        "recalcs_per_s": ("max", 2.0),
        "nodes": ("max", 9500),
        "listeners": ("max", 900),
        "heap_used": ("max", 22_000_000),
        "font_combos": ("max", 24),
    },
}


def _kit() -> Any:
    if __package__:
        return importlib.import_module(f"{__package__}.kit")
    return importlib.import_module("kit")


async def start(
    name: str,
    *,
    accessibility: bool = False,
    unique: bool = True,
    **kwargs: Any,
) -> Any:
    """A review run with accessibility off before the first load and its own run
    name."""
    return await _kit().start(
        name, accessibility=accessibility, unique=unique, **kwargs
    )


async def fresh_browser(
    ui: Any,
    *,
    width: int = 1440,
    height: int = 900,
    dark: bool = False,
    reduced_motion: bool = False,
    accessibility: bool = False,
    dpr: float | None = None,
    browser_args: Sequence[str] = (),
) -> None:
    """A new Chrome on the same daemon and web server. A heap snapshot leaves the
    renderer's malloc inflated and font caches live per process."""
    await _kit().open_browser(
        ui,
        width=width,
        height=height,
        dark=dark,
        reduced_motion=reduced_motion,
        accessibility=accessibility,
        dpr=dpr,
        browser_args=browser_args,
    )


async def metrics(ui: Any) -> dict[str, float]:
    await ui.page.cdp.send("Performance.enable", {})
    found = await ui.page.cdp.send("Performance.getMetrics", {})
    return {m["name"]: m["value"] for m in found["metrics"]}


async def processes(ui: Any) -> list[dict[str, Any]]:
    """Chrome's processes: type, pid and the CPU seconds each has used."""
    found = await ui.browser.cdp.send("SystemInfo.getProcessInfo", {})
    return found["processInfo"]


def footprint(pid: int) -> int | None:
    """What the task manager calls a process's memory footprint, in bytes
    (macOS footprint); resident memory where that tool is missing."""
    try:
        out = subproc.run(
            ["footprint", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        ).stdout
    except FileNotFoundError:
        out = ""
    found = re.search(r"Footprint:\s+([\d.]+)\s+(KB|MB|GB)", out)
    if found:
        scale = {"KB": 1 << 10, "MB": 1 << 20, "GB": 1 << 30}[found.group(2)]
        return int(float(found.group(1)) * scale)
    rss = subproc.run(
        ["ps", "-o", "rss=", "-p", str(pid)],
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()
    return int(rss) * 1024 if rss else None


async def renderer(ui: Any) -> int | None:
    """The pid of the renderer drawing the review page. CDP does not map
    pages to processes; the review page is the only one doing work, so it
    is the renderer that has used the most CPU."""
    found = [p for p in await processes(ui) if p["type"] == "renderer"]
    return max(found, key=lambda p: p["cpuTime"])["id"] if found else None


async def collect_garbage(ui: Any, rounds: int = 2) -> None:
    for _ in range(rounds):
        await ui.page.cdp.send("HeapProfiler.collectGarbage", {})


async def memory(ui: Any) -> dict[str, Any]:
    """Memory the page keeps after two forced collections."""
    cdp = ui.page.cdp
    await collect_garbage(ui, 2)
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
    timer = Stopwatch()
    await await_window(seconds)
    after, now = await metrics(ui), await processes(ui)
    elapsed = timer.elapsed()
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
    await await_window(seconds)
    found = (await cdp.send("Profiler.stop", {}))["profile"]
    await asyncio.to_thread(Path(path).write_text, json.dumps(found))
    return hot(found)


def hot(found: dict[str, Any], count: int = 20) -> list[tuple[str, float]]:
    nodes = {n["id"]: n["callFrame"] for n in found["nodes"]}
    spent: collections.Counter[str] = collections.Counter()
    for sample, delta in zip(found["samples"], found["timeDeltas"], strict=True):
        frame = nodes[sample]
        where = frame["url"].rsplit("/", 1)[-1]
        name = frame["functionName"] or "(anonymous)"
        spent[f"{name} {where}:{frame['lineNumber'] + 1}" if where else name] += delta
    return [(k, round(v / 1000, 1)) for k, v in spent.most_common(count)]


_PY_DIR = str(Path(__file__).resolve().parents[3] / "python")


def _open_write(target: Path) -> TextIO:
    target.parent.mkdir(parents=True, exist_ok=True)
    return target.open("w", encoding="utf-8")


async def snapshot(ui: Any, path: str | Path) -> Path:
    """Write a heap snapshot to path after a forced collection. The chunks go
    straight to the file, so the kernel never holds the whole snapshot.

    Note: V8/Blink heap snapshot serialization permanently retains ~9-10 MB of
    renderer malloc for the rest of this page's life. Take snapshots last, or
    call `await perf.fresh_browser(ui)` before measuring native memory again.
    """
    if _PY_DIR not in sys.path:
        sys.path.insert(0, _PY_DIR)
    from albedo_plugins.browser.errors import WaitTimeout

    cdp, path = ui.page.cdp, Path(path)

    await cdp.send("HeapProfiler.enable", {})
    await cdp.send("HeapProfiler.collectGarbage", {})
    chunks = cdp.connection.subscribe(
        "HeapProfiler.addHeapSnapshotChunk",
        cdp.session_id,
        capacity=1 << 20,
        max_bytes=1 << 30,
    )
    try:
        out = await asyncio.to_thread(_open_write, path)
        try:
            taking = asyncio.create_task(
                cdp.send("HeapProfiler.takeHeapSnapshot", {"reportProgress": False})
            )
            while not taking.done() or not chunks._queue.empty():
                try:
                    chunk = (await chunks.next(timeout=1))["chunk"]
                    await asyncio.to_thread(out.write, chunk)
                except WaitTimeout:
                    continue
            await taking
        finally:
            await asyncio.to_thread(out.close)
    finally:
        chunks.close()
    return path


async def without_accessibility(ui: Any) -> None:
    """Turn off the accessibility tree the browser binding enables on every
    page, and reload if it was previously enabled. Prefer `perf.start()`, which
    disables Accessibility before the first navigation."""
    was_enabled = getattr(ui, "accessibility", True)
    for state in ui.page._sessions.values():
        await state.cdp.send("Accessibility.disable", {})
    ui.accessibility = False
    if was_enabled:
        await ui.reload()


async def _capture_trace(
    ui: Any,
    categories: Sequence[str],
    action: Callable[[Any], Awaitable[None]],
    path: str | Path | None = None,
    *,
    memory_triggers: list[dict[str, Any]] | None = None,
) -> list[dict[str, Any]]:
    cdp = ui.browser.cdp
    temporary: Path | None = None
    if path is None:
        fd, raw_name = tempfile.mkstemp(prefix="albedo-ux-trace-", suffix=".json")
        os.close(fd)
        target = temporary = Path(raw_name)
    else:
        target = Path(path)
        await asyncio.to_thread(target.parent.mkdir, parents=True, exist_ok=True)
    done = cdp.connection.subscribe(
        "Tracing.tracingComplete", cdp.session_id, capacity=4, max_bytes=1 << 16
    )
    trace_config: dict[str, Any] = {
        "includedCategories": list(categories),
        "excludedCategories": ["*"],
    }
    if memory_triggers is not None:
        trace_config["memoryDumpConfig"] = {"triggers": memory_triggers}
    try:
        await cdp.send(
            "Tracing.start",
            {"traceConfig": trace_config, "transferMode": "ReturnAsStream"},
        )
        await action(cdp)
        await cdp.send("Tracing.end", {})
        stream = (await done.next(timeout=120))["stream"]
        out = await asyncio.to_thread(_open_write, target)
        try:
            while True:
                chunk = await cdp.send("IO.read", {"handle": stream, "size": 1 << 20})
                await asyncio.to_thread(out.write, chunk["data"])
                if chunk.get("eof"):
                    break
        finally:
            await asyncio.to_thread(out.close)
        await cdp.send("IO.close", {"handle": stream})
        parsed = json.loads(await asyncio.to_thread(target.read_text))
        return parsed["traceEvents"] if isinstance(parsed, dict) else parsed
    finally:
        done.close()
        if temporary is not None:
            await asyncio.to_thread(temporary.unlink, missing_ok=True)


async def breakdown(
    ui: Any, path: str | Path | None = None, pid: int | None = None
) -> dict[str, int]:
    """The review page renderer's memory by allocator (v8, blink_gc,
    partition_alloc, malloc, skia, cc, font_caches, ...), from one detailed
    memory-infra dump. When path is given, the trace is saved for chrome://tracing."""
    pid = pid or await renderer(ui)

    async def dump(cdp: Any) -> None:
        await cdp.send("Tracing.requestMemoryDump", {"levelOfDetail": "detailed"})

    events = await _capture_trace(
        ui,
        ["disabled-by-default-memory-infra"],
        dump,
        path,
        memory_triggers=[],
    )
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


async def allocators(
    ui: Any, path: str | Path | None = None, pid: int | None = None
) -> dict[str, int]:
    """Live and committed bytes per renderer allocator after a forced gc, with
    macOS SF font instances."""
    await collect_garbage(ui, 2)
    pid = pid or await renderer(ui)

    async def dump(cdp: Any) -> None:
        await cdp.send("Tracing.requestMemoryDump", {"levelOfDetail": "detailed"})

    events = await _capture_trace(
        ui,
        ["disabled-by-default-memory-infra"],
        dump,
        path,
        memory_triggers=[],
    )
    raw: dict[str, dict[str, int]] = {}
    for event in events:
        if event.get("ph") != "v" or event.get("pid") != pid:
            continue
        for name, entry in event["args"]["dumps"].get("allocators", {}).items():
            attrs = entry.get("attrs", {})
            parsed = {
                k: int(v["value"], 16)
                for k, v in attrs.items()
                if isinstance(v, dict) and v.get("units") in ("bytes", "objects")
            }
            if parsed:
                raw[name] = parsed

    def attr(name: str, key: str = "size") -> int:
        return raw.get(name, {}).get(key, 0)

    sf_bucket = attr(
        "malloc/allocated_objects/partitions/allocator/buckets/bucket_0458752"
    )
    return {
        "malloc": attr("malloc"),
        "malloc_live": attr("malloc/allocated_objects"),
        "blink_gc": attr("blink_gc"),
        "blink_gc_live": (
            attr("blink_gc/main/allocated_objects")
            or attr("blink_gc/main/heap", "allocated_objects_size")
        ),
        "v8": attr("v8"),
        "v8_live": (
            attr("v8/main/heap", "allocated_objects_size") or attr("v8/main/heap")
        ),
        "cc": attr("cc"),
        "skia": attr("skia"),
        "shared_memory": attr("shared_memory"),
        "partition_alloc": attr("partition_alloc"),
        "font_caches": attr("font_caches"),
        "sf_font_instances": round(sf_bucket / 458_752) if sf_bucket else 0,
    }


_MAIN_THREAD_EVENTS = frozenset(
    {
        "FireAnimationFrame",
        "ProxyMain::BeginMainFrame",
        "Layout",
        "UpdateLayoutTree",
        "Paint",
    }
)


def _pick_renderer_pid(
    busy_ms: collections.Counter[tuple[int, int]], proc_names: dict[int, str]
) -> int:
    rend_totals: collections.Counter[int] = collections.Counter()
    for (pid, _tid), ms in busy_ms.items():
        if proc_names.get(pid, "").startswith("Renderer"):
            rend_totals[pid] += ms
    if rend_totals:
        return rend_totals.most_common(1)[0][0]
    # An idle renderer can log no RunTask events at all.
    renderer_pids = [
        pid for pid, name in proc_names.items() if name.startswith("Renderer")
    ]
    return renderer_pids[0] if renderer_pids else -1


def _count_trace_frames(
    events: list[dict[str, Any]],
    rp: int,
    proc_names: dict[int, str],
    thread_names: dict[tuple[int, int], str],
) -> collections.Counter[str]:
    counts: collections.Counter[str] = collections.Counter()
    for e in events:
        if e.get("ph") != "X":
            continue
        name = e.get("name", "")
        if (
            e.get("pid") == rp
            and thread_names.get((rp, e.get("tid", -1))) == "CrRendererMain"
        ):
            if name in _MAIN_THREAD_EVENTS:
                counts[name] += 1
        elif (
            proc_names.get(e.get("pid", -1), "").startswith("GPU")
            and name == "Display::DrawAndSwap"
        ):
            counts["Display::DrawAndSwap"] += 1
    return counts


def summarize_trace_events(
    events: list[dict[str, Any]], elapsed: float
) -> dict[str, float]:
    proc_names = {
        e["pid"]: e["args"].get("name", "")
        for e in events
        if e.get("ph") == "M" and e.get("name") == "process_name"
    }
    thread_names = {
        (e["pid"], e["tid"]): e["args"].get("name", "")
        for e in events
        if e.get("ph") == "M" and e.get("name") == "thread_name"
    }
    top_tasks = {"ThreadControllerImpl::RunTask", "ThreadPool_RunTask"}
    busy_ms: collections.Counter[tuple[int, int]] = collections.Counter()
    for e in events:
        if e.get("ph") == "X" and e.get("name") in top_tasks:
            busy_ms[e["pid"], e["tid"]] += e.get("tdur", e.get("dur", 0)) / 1e3

    rp = _pick_renderer_pid(busy_ms, proc_names)
    span = max(elapsed, 0.001)

    def thread_rate(pred: Callable[[int, str], bool]) -> float:
        return round(
            sum(
                ms
                for (p, t), ms in busy_ms.items()
                if pred(p, thread_names.get((p, t), ""))
            )
            / span,
            2,
        )

    counts = _count_trace_frames(events, rp, proc_names, thread_names)

    return {
        "span": round(span, 2),
        "main_ms_s": thread_rate(lambda p, t: p == rp and t == "CrRendererMain"),
        "compositor_ms_s": thread_rate(lambda p, t: p == rp and t == "Compositor"),
        "renderer_ms_s": thread_rate(lambda p, _t: p == rp),
        "gpu_viz_ms_s": thread_rate(
            lambda p, t: (
                proc_names.get(p, "").startswith("GPU") and t == "VizCompositorThread"
            )
        ),
        "gpu_ms_s": thread_rate(lambda p, _t: proc_names.get(p, "").startswith("GPU")),
        "raf_per_s": round(counts["FireAnimationFrame"] / span, 2),
        "frames_per_s": round(counts["ProxyMain::BeginMainFrame"] / span, 2),
        "trace_layouts_per_s": round(counts["Layout"] / span, 2),
        "trace_recalcs_per_s": round(counts["UpdateLayoutTree"] / span, 2),
        "paints_per_s": round(counts["Paint"] / span, 2),
        "draws_per_s": round(counts["Display::DrawAndSwap"] / span, 2),
    }


async def trace(
    ui: Any,
    seconds: float,
    path: str | Path | None = None,
    *,
    categories: Sequence[str] = TRACE_CATEGORIES,
) -> dict[str, float]:
    """Capture a Chrome trace for seconds and return thread-CPU ms/s and
    frame/layout rates."""
    elapsed = seconds

    async def wait(_cdp: Any) -> None:
        nonlocal elapsed
        elapsed = await await_window(seconds)

    events = await _capture_trace(ui, categories, wait, path)
    return summarize_trace_events(events, elapsed)


async def counts(ui: Any, *, idle_seconds: float = 2.0) -> dict[str, Any]:
    """Counts at idle that don't depend on how fast the machine is: rAF callbacks,
    frames, layouts and style recalcs per second, DOM nodes, listeners, documents,
    JS heap after gc, font combinations and running infinite animations."""
    cdp = ui.page.cdp
    await collect_garbage(ui, 2)
    heap = await cdp.send("Runtime.getHeapUsage", {})
    dom = await cdp.send("Memory.getDOMCounters", {})
    combos: list[str] = await ui.js(FONT_COMBOS_JS)
    animations: list[str] = await ui.js(ANIMATIONS_JS)

    before = await metrics(ui)
    elapsed = idle_seconds

    async def wait(_browser_cdp: Any) -> None:
        nonlocal elapsed
        elapsed = await await_window(idle_seconds)

    events = await _capture_trace(
        ui,
        (
            "devtools.timeline",
            "disabled-by-default-devtools.timeline.frame",
            "blink",
            "cc",
            "viz",
        ),
        wait,
    )
    after = await metrics(ui)
    traced = summarize_trace_events(events, elapsed)
    span = max(elapsed, 0.001)
    return {
        "raf_per_s": traced["raf_per_s"],
        "frames_per_s": traced["frames_per_s"],
        "layouts_per_s": round(
            (after["LayoutCount"] - before.get("LayoutCount", 0)) / span, 2
        ),
        "recalcs_per_s": round(
            (after["RecalcStyleCount"] - before.get("RecalcStyleCount", 0)) / span, 2
        ),
        "nodes": dom["nodes"],
        "listeners": dom["jsEventListeners"],
        "documents": dom["documents"],
        "heap_used": heap["usedSize"],
        "font_combos": len(combos),
        "animations": animations,
    }


async def wheel_up(
    ui: Any,
    w: str = "w0",
    *,
    notches: int = 15,
    delta_y: float = -240,
    interval: float = 0.03,
    settle: float = 0.8,
) -> dict[str, Any]:
    """Scrolls chat window `w` up with real wheel events. Flags the list flipping
    between two drawn ranges (scrollHeight alternating every frame) and snap-backs
    to the end."""
    window = await ui.window(w)
    started = await ui.js(WHEEL_TRACE_JS, window["id"])
    cx, cy = started["center"]
    st0, sh0, ch0 = started["initial"]
    start_dist = max(0, sh0 - st0 - ch0)

    for _ in range(notches):
        await ui.wheel(cx, cy, 0, delta_y, wait=interval)
    await await_window(settle)
    frames: list[list[int]] = await ui.js(
        "() => { window.__albedoWheelStop = true;"
        " return window.__albedoWheelFrames ?? []; }"
    )
    final_st, final_sh, final_ch = await ui.scroll(w)
    end_dist = max(0, final_sh - final_st - final_ch)

    oscillating = [
        i
        for i in range(2, len(frames))
        if frames[i][2] == frames[i - 2][2] and frames[i][2] != frames[i - 1][2]
    ]
    peaked = start_dist
    snap_backs = 0
    for _t, st, sh, ch, _lo, _hi in frames:
        dist = max(0, sh - st - ch)
        peaked = max(peaked, dist)
        if peaked >= 400 and dist < 50:
            snap_backs += 1
            peaked = dist

    return {
        "frames": len(frames),
        "start_distance": start_dist,
        "end_distance": end_dist,
        "grew_distance": end_dist - start_dist,
        "oscillating_frames": len(oscillating),
        "snap_backs": snap_backs,
    }


def format_stat(values: Sequence[float | int], *, precision: int = 2) -> str:
    ordered = sorted(values)
    med = statistics.median(ordered)
    if all(isinstance(v, int) and not isinstance(v, bool) for v in ordered):
        if med == int(med):
            return f"{int(med)} [{ordered[0]}-{ordered[-1]}]"
        return f"{med:.1f} [{ordered[0]}-{ordered[-1]}]"
    return (
        f"{med:.{precision}f} [{ordered[0]:.{precision}f}-{ordered[-1]:.{precision}f}]"
    )


def _is_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _infer_metric_keys(rows: Sequence[Mapping[str, Any]], group_key: str) -> list[str]:
    seen: list[str] = []
    for row in rows:
        for k, v in row.items():
            if k not in (group_key, "rep") and _is_number(v) and k not in seen:
                seen.append(k)
    return seen


def _summarize_variant(
    items: Sequence[Mapping[str, Any]], metrics_keys: Sequence[str]
) -> dict[str, dict[str, Any]]:
    summary: dict[str, dict[str, Any]] = {}
    for key in metrics_keys:
        vals = [r[key] for r in items if key in r and _is_number(r[key])]
        if not vals:
            continue
        ordered = sorted(vals)
        med = statistics.median(ordered)
        summary[key] = {
            "n": len(ordered),
            "median": med,
            "min": ordered[0],
            "max": ordered[-1],
            "spread": round(ordered[-1] - ordered[0], 4),
            "text": format_stat(ordered),
        }
    return summary


def summarize(
    rows: Sequence[Mapping[str, Any]],
    metrics_keys: Sequence[str] | None = None,
    *,
    group_key: str = "variant",
) -> dict[str, dict[str, dict[str, Any]]]:
    grouped: dict[str, list[Mapping[str, Any]]] = collections.defaultdict(list)
    for row in rows:
        grouped[str(row.get(group_key, "default"))].append(row)
    keys = _infer_metric_keys(rows, group_key) if metrics_keys is None else metrics_keys
    return {
        variant: _summarize_variant(items, keys) for variant, items in grouped.items()
    }


async def interleave(
    variants: Mapping[str, Callable[[int], Awaitable[dict[str, Any]]]],
    *,
    reps: int = 3,
    rotate: bool = True,
) -> tuple[list[dict[str, Any]], dict[str, dict[str, dict[str, Any]]]]:
    """Rotates the variants' order every rep, so drift on the host lands on all
    of them."""
    labels = list(variants.keys())
    if not labels:
        raise ValueError("variants must not be empty")
    rows: list[dict[str, Any]] = []
    for rep in range(reps):
        order = (
            labels[rep % len(labels) :] + labels[: rep % len(labels)]
            if rotate
            else labels
        )
        for label in order:
            measured = await variants[label](rep)
            rows.append({"variant": label, "rep": rep, **measured})
    return rows, summarize(rows)


def _evaluate_scenario_budget(
    scenario_name: str,
    measured: Mapping[str, Any],
    rules: Mapping[str, tuple[str, float]],
) -> list[str]:
    failures: list[str] = []
    anims = measured.get("animations") or []
    hint = f" (running infinite animations: {', '.join(anims)})" if anims else ""
    for key, (direction, limit) in rules.items():
        value = measured.get(key)
        if value is None:
            failures.append(f"{scenario_name}.{key}: missing metric")
            continue
        if direction == "max" and value > limit:
            extra = hint if key.endswith("_per_s") else ""
            failures.append(
                f"{scenario_name}.{key} grew to {value} (budget <= {limit}){extra}"
            )
        elif direction == "min" and value < limit:
            failures.append(
                f"{scenario_name}.{key} fell to {value} (budget >= {limit})"
            )
    return failures


def evaluate_budgets(
    scenarios: Mapping[str, Mapping[str, Any]],
    budgets: Mapping[str, Mapping[str, tuple[str, float]]] = DEFAULT_BUDGETS,
) -> list[str]:
    failures: list[str] = []
    for scenario_name, rules in budgets.items():
        if scenario_name not in scenarios:
            failures.append(f"{scenario_name}: scenario missing from measurement")
            continue
        failures.extend(
            _evaluate_scenario_budget(scenario_name, scenarios[scenario_name], rules)
        )
    return failures


async def _wait_idle(ui: Any, *, focused_pty: bool = False) -> None:
    """Wait for focus state, fonts, finite animations, and layout frames to settle."""
    await ui.js("() => document.fonts?.ready")
    await ui.wait_js(
        """(focusedPty) => {
          const inPty = !!document.activeElement?.closest(
            '.window-slot[data-type=pty]'
          );
          if (focusedPty ? !inPty : !!document.activeElement?.closest('.window-slot')) {
            return false;
          }
          const finiteRunning = document
            .getAnimations({ subtree: true })
            .some((a) => {
              const timing = a.effect?.getComputedTiming?.() ?? {};
              return a.playState === 'running' && timing.iterations !== Infinity;
            });
          return !finiteRunning;
        }""",
        focused_pty,
        limit=10.0,
        label="idle benchmark state",
    )
    await ui.frames(6)


async def check(
    *,
    base: str | Path | None = None,
    dist: str | Path | None = None,
    idle_seconds: float = 2.0,
    budgets: Mapping[str, Mapping[str, tuple[str, float]]] = DEFAULT_BUDGETS,
) -> dict[str, Any]:
    """Without dist, builds this checkout's web client into a temporary directory:
    an old <base>/dist would check code that isn't this checkout's."""
    timer = Stopwatch()
    with contextlib.ExitStack() as owned:
        if dist is None:
            temp_root = Path(
                owned.enter_context(
                    tempfile.TemporaryDirectory(prefix="albedo-web-check-")
                )
            )
            served_dist = await _kit().build(temp_root / "dist")
        else:
            served_dist = Path(dist)
            if not (served_dist / "index.html").is_file():
                raise FileNotFoundError(f"no built web client in {served_dist}")
        ui = await start(
            "web-perf-check",
            base=base,
            dist=served_dist,
            accessibility=False,
            unique=True,
        )
        try:
            scenarios: dict[str, Any] = {}

            await ui.fresh("tiles")
            await ui.open_chat("a huge chat")
            await ui.blur()
            await _wait_idle(ui)
            scenarios["huge_chat"] = await counts(ui, idle_seconds=idle_seconds)
            scenarios["huge_chat_wheel"] = await wheel_up(ui, "w0")

            await ui.load("tiles-basic")
            term = await ui.window("w3")
            tx, ty, tw, th = term["box"]
            await ui.click(tx + tw / 2, ty + th / 2)
            await _wait_idle(ui, focused_pty=True)
            scenarios["terminal_focused"] = {
                **(await counts(ui, idle_seconds=idle_seconds)),
                "webgl": int(
                    await ui.js("() => !!document.querySelector('.pty-view canvas')")
                ),
            }

            await ui.blur()
            await _wait_idle(ui)
            scenarios["terminal_unfocused"] = await counts(
                ui, idle_seconds=idle_seconds
            )

            await ui.load("dense")
            await ui.blur()
            await _wait_idle(ui)
            scenarios["dense"] = await counts(ui, idle_seconds=idle_seconds)

            page_errors = await ui.errors()
            failures = evaluate_budgets(scenarios, budgets)
            if page_errors:
                failures.append(f"page errors observed: {page_errors}")

            import transcript_paging_check

            try:
                await transcript_paging_check.check_history_arriving(ui)
            except AssertionError as torn:
                failures.append(f"chat rows tore while replies arrived: {torn}")

            return {
                "verdict": "fail" if failures else "pass",
                "elapsed_s": round(timer.elapsed(), 2),
                "scenarios": scenarios,
                "page_errors": page_errors,
                "failures": failures,
            }
        finally:
            await ui.stop()


# The rest runs as its own process: python3 perf.py heap ... | python3 perf.py check ...


def classes(path: Path) -> dict[str, list[int]]:
    """Self size and count per constructor or kind in a heap snapshot."""
    data = json.loads(path.read_text(encoding="utf-8"))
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


def _seed_fresh_base(base: Path) -> Path:
    import seed as seed_mod
    from lifecycle_support import acquire_base

    if not os.environ.get("ALBEDO_UX_CLI"):
        print("cli build", flush=True)
        seed_mod.sh(
            *seed_mod.dev_argv(
                "go", "-C", "cli", "build", "-o", "bin/", "./cmd/albedo..."
            ),
            cwd=seed_mod.ROOT,
        )
    resolved = base.resolve()
    with acquire_base(resolved, exclusive=True):
        active = list((resolved / "runs").glob("*/.active"))
        if active:
            raise RuntimeError(f"unfinished review runs prevent reseeding: {active}")
        seed_mod.seed(resolved)
    return resolved / "dist"


def _run_check_cli(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="perf.py check",
        description=(
            "Run count-based web performance, wheel-scroll and chat layout checks."
        ),
    )
    parser.add_argument("--base", type=Path, default=None, help="Seeded ALBEDO_UX base")
    parser.add_argument(
        "--dist",
        type=Path,
        default=None,
        help="Prebuilt web dist (default: build this checkout into a temp dir)",
    )
    parser.add_argument(
        "--seed",
        action="store_true",
        help=(
            "Build this checkout's CLI and seed --base (or $ALBEDO_UX) before checking"
        ),
    )
    parser.add_argument("--idle-seconds", type=float, default=2.0)
    parser.add_argument("--out", type=Path, default=None, help="Write JSON report")
    args = parser.parse_args(argv)

    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    dist = args.dist
    if args.seed:
        target_base = (
            args.base
            if args.base is not None
            else Path(os.environ.get("ALBEDO_UX", "/tmp/albedo-review"))
        )
        seeded_dist = _seed_fresh_base(target_base)
        if dist is None:
            dist = seeded_dist
    result = asyncio.run(
        check(base=args.base, dist=dist, idle_seconds=args.idle_seconds)
    )
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(result, indent=2) + "\n")
    for name, metrics_map in result["scenarios"].items():
        summary = ", ".join(
            f"{k}={v}" for k, v in metrics_map.items() if k != "animations"
        )
        print(f"  {name:20s} {summary}")
    if result["failures"]:
        print(f"FAIL web perf check ({result['elapsed_s']}s):", file=sys.stderr)
        for line in result["failures"]:
            print(f"  - {line}", file=sys.stderr)
        return 1
    print(f"PASS web perf check ({result['elapsed_s']}s)")
    return 0


if __name__ == "__main__":
    if len(sys.argv) in (3, 4) and sys.argv[1] == "heap":
        heap(sys.argv[2:])
    elif len(sys.argv) >= 2 and sys.argv[1] == "check":
        raise SystemExit(_run_check_cli(sys.argv[2:]))
    else:
        raise SystemExit(
            "usage: perf.py heap a.heapsnapshot [b.heapsnapshot]"
            " | perf.py check [--base PATH] [--dist PATH] [--out PATH]"
        )
