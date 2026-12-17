"""Drive a UI review of the web client from an albedo python kernel.

Each review run copies the home seed.py built, starts the fake model, a
private daemon, `albedo web` and a Chrome page, and hands back a Review whose
methods click, type, drag, read the board and take screenshots::

    import sys; sys.path.insert(0, "test/manual/ux"); import kit
    ui = await kit.start("unique-run-name")
    try:
        await ui.load("sections")
        show_image(await ui.shot("sections"))
    finally:
        await ui.stop()

Windows are named w0, w1, ... in the order the active board first opened
them, the same names layout() prints. Coordinates are page CSS pixels.
"""

import asyncio
import base64
import contextlib
import hashlib
import importlib
import inspect
import json
import os
import re
import shutil
import signal
import sys
from collections.abc import Awaitable, Callable, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, BinaryIO

from lifecycle_support import acquire_base, reserve_run
from lifecycle_support import processes as home_processes
from lifecycle_support import reap as reap_home
from seed import ROOT, daemon_env, fake_model_argv, find_cli, web_build, web_deps_argv

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from manual.bench.timing import GesturePacer


@dataclass
class _StopReport:
    gone: bool
    detail: str = ""

    def report(self) -> str:
        return self.detail


class _StandaloneJob:
    def __init__(
        self,
        argv: tuple[str, ...],
        *,
        cwd: str | Path | None = None,
        env: dict[str, str] | None = None,
        timeout: float = 300,
    ) -> None:
        self.argv = list(argv)
        self._cwd = str(cwd) if cwd is not None else None
        self._env = {**os.environ, **env} if env is not None else None
        self._timeout = timeout
        self._proc: asyncio.subprocess.Process | None = None
        self._lines: list[str] = []
        self._line_event = asyncio.Event()
        self._reader_task: asyncio.Task[None] | None = None
        self._started = asyncio.create_task(self._launch())

    async def _launch(self) -> None:
        self._proc = await asyncio.create_subprocess_exec(
            *self.argv,
            cwd=self._cwd,
            env=self._env,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            start_new_session=True,
        )
        self._reader_task = asyncio.create_task(self._pump())

    async def _pump(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        while raw := await self._proc.stdout.readline():
            self._lines.append(raw.decode(errors="replace"))
            self._line_event.set()
        self._line_event.set()

    async def wait_for(self, needle: str) -> str:
        await self._started
        assert self._proc is not None
        seen = 0
        while True:
            while seen < len(self._lines):
                line = self._lines[seen]
                seen += 1
                if needle in line:
                    return line
            if self._proc.returncode is not None and (
                self._reader_task is None or self._reader_task.done()
            ):
                tail = "".join(self._lines[-10:])
                raise RuntimeError(
                    f"{self.argv[0]} exited {self._proc.returncode}"
                    f" before {needle!r}: {tail}"
                )
            self._line_event.clear()
            if seen < len(self._lines):
                continue
            await self._line_event.wait()

    async def text(self, *, check: bool = True) -> str:
        await self._started
        assert self._proc is not None
        async with asyncio.timeout(self._timeout):
            code = await self._proc.wait()
            if self._reader_task is not None:
                await self._reader_task
        out = "".join(self._lines)
        if check and code != 0:
            tail = "".join(self._lines[-15:])
            raise RuntimeError(f"{' '.join(self.argv)} exited {code}: {tail}")
        return out

    async def stop(self) -> _StopReport:
        await self._started
        if self._proc is None or self._proc.returncode is not None:
            return _StopReport(True)
        try:
            os.killpg(self._proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            return _StopReport(True)
        try:
            async with asyncio.timeout(5):
                await self._proc.wait()
        except TimeoutError:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(self._proc.pid, signal.SIGKILL)
            try:
                async with asyncio.timeout(5):
                    await self._proc.wait()
            except TimeoutError:
                return _StopReport(False, f"pid {self._proc.pid} did not exit")
        if self._reader_task is not None and not self._reader_task.done():
            self._reader_task.cancel()
        return _StopReport(True)


class _StandaloneTools:
    """What the kernel binds (run, browser, show_image), for running outside
    one as CI does."""

    @property
    def browser(self) -> Any:
        py_dir = str(ROOT / "python")
        if py_dir not in sys.path:
            sys.path.insert(0, py_dir)
        # Install the shipped runtime and binding roots as kernel startup does.
        importlib.import_module("albedo_api")
        return importlib.import_module("albedo_plugins.browser").browser

    def run(
        self,
        program: str | Path,
        *args: str | Path,
        cwd: str | Path | None = None,
        env: dict[str, str] | None = None,
        timeout: float = 300,
    ) -> _StandaloneJob:
        return _StandaloneJob(
            tuple(str(x) for x in (program, *args)),
            cwd=cwd,
            env=env,
            timeout=timeout,
        )

    def show_image(self, *_sources: Any) -> None:
        return None


def _load_tools() -> Any:
    try:
        return importlib.import_module("albedo")
    except ModuleNotFoundError:
        return _StandaloneTools()


_IMPORT_BASE = Path(os.environ.get("ALBEDO_UX", "/tmp/albedo-review")).resolve()
BASE = _IMPORT_BASE
try:
    CLI = str(find_cli(_IMPORT_BASE))
except FileNotFoundError:
    CLI = str(ROOT / "cli/bin/albedo")
_IMPORT_CLI = CLI
tools: Any = _load_tools()


def base_dir(base: Path | str | None = None) -> Path:
    if base is not None:
        return Path(base).resolve()
    if BASE != _IMPORT_BASE:
        return Path(BASE).resolve()
    return Path(os.environ.get("ALBEDO_UX", "/tmp/albedo-review")).resolve()


def cli_path(base: Path | None = None) -> str:
    """A kit.CLI the caller set wins over discovery."""
    if CLI != _IMPORT_CLI:
        return str(find_cli(base, explicit=CLI))
    return str(find_cli(base))


ALT, CTRL, META, SHIFT = 1, 2, 4, 8
LEAST = 160  # Scenario minimum, not a refusal rule for every production drop.

BOARD = """const active = JSON.parse(
  localStorage.getItem('albedo.boards.v1') ?? '{}'
).active;
const board = JSON.parse(
  localStorage.getItem('albedo.board.v3:' + active) ?? 'null'
);
const ids = Object.keys(board?.windows ?? {});
const label = (id) => 'w' + ids.indexOf(id);"""

WINDOWS = (
    "() => {"
    + BOARD
    + """
return [...document.querySelectorAll('.board-view .window-slot')]
  .filter((s) => !s.closest('.window-parking'))
  .map((s) => {
    const h = s.querySelector('.window-handle h2') ?? s.querySelector('header h2');
    const hr = h?.getBoundingClientRect();
    const r = s.getBoundingClientRect();
    return {
      w: label(s.dataset.id), id: s.dataset.id,
      type: s.dataset.type, place: s.dataset.place,
      shown: s.checkVisibility() && r.width > 0,
      selected: s.classList.contains('selected'),
      head: hr ? [Math.round(hr.x + 20), Math.round(hr.y + hr.height / 2)] : null,
      box: [r.x, r.y, r.width, r.height].map(Math.round),
    };
  });
}"""
)

LAYOUT = (
    "() => {"
    + BOARD
    + """
if (!board) return null;
const show = (t) => (t.name ? JSON.stringify(t.name) + ':' : '') + (
  t.kind === 'leaf'
    ? label(t.window)
    : t.kind + (t.kind === 'split' ? '-' + t.axis : '') + '('
      + t.children.map((c) => show(c.tile ?? c)).join(',') + ')'
);
return show(board.root);
}"""
)

CANVAS_TILES = """() => [
  ...document.querySelectorAll('.canvas-tile.nested')
].map((c) => {
  const r = c.getBoundingClientRect();
  return [r.x, r.y, r.width, r.height].map(Math.round);
})"""

OVERLAY = """() => {
  const p = document.querySelector('.docking .preview')?.getBoundingClientRect();
  return { hint: document.querySelector('.docking .hint')?.textContent.trim() ?? null,
    preview: p ? [p.x, p.y, p.width, p.height].map(Math.round) : null };
}"""

FOCUSED = """() => {
  const a = document.activeElement; const r = a.getBoundingClientRect();
  return {
    tag: a.tagName, cls: String(a.className).slice(0, 60),
    label: a.getAttribute('aria-label') ?? a.title ?? '',
    window: a.closest('.window-slot')?.dataset.id ?? null,
    box: [r.x, r.y, r.width, r.height].map(Math.round),
  };
}"""

# Collects page errors on every document, so a reload keeps listening.
ERRORS = """window.__albedoAudit = true;
window.__errs = [];
addEventListener('error', (e) => __errs.push(String(e.message)));
addEventListener('unhandledrejection', (e) =>
  __errs.push('unhandled: ' + String(e.reason))
);
const consoleError = console.error;
console.error = (...a) => {
  __errs.push(a.map(String).join(' '));
  consoleError(...a);
};"""

_PAGE_READY = """() => {
  const phone = document.querySelector('.phone');
  const shell = document.querySelector('.shell');
  if (!phone && !shell) return false;
  if (phone) {
    return !!(
      phone.querySelector('.chat .thread:not(.waiting)')
      || phone.querySelector('.sessions button, .sessions .none')
    );
  }
  if (!document.querySelector('.board-view')) return false;
  if (document.querySelector('header.topbar .link')) return false;
  const slots = [...document.querySelectorAll('.board-view .window-slot')]
    .filter((s) => !s.closest('.window-parking') && s.checkVisibility());
  for (const slot of slots) {
    if (slot.dataset.type === 'session') {
      if (!slot.querySelector('.thread:not(.waiting)')) return false;
    } else if (slot.dataset.type === 'pty') {
      if (!slot.querySelector('.pty-view .xterm')) return false;
    }
  }
  return true;
}"""

_BOARD_SAVED = """() => {
  const boards = JSON.parse(localStorage.getItem('albedo.boards.v1') ?? '{}');
  if (!boards.active) return false;
  const board = JSON.parse(
    localStorage.getItem('albedo.board.v3:' + boards.active) ?? 'null'
  );
  if (!board?.root || !board.windows) return false;
  const view = document.querySelector('.board-view');
  if (!view) return false;
  if (view.classList.contains('tiled') !== (board.root.kind !== 'canvas')) {
    return false;
  }
  const slots = [...document.querySelectorAll('.board-view .window-slot')]
    .filter((s) => !s.closest('.window-parking'));
  if (slots.length !== Object.keys(board.windows).length) return false;
  for (const s of slots) {
    if (!Object.prototype.hasOwnProperty.call(board.windows, s.dataset.id)) {
      return false;
    }
  }
  const domFloats = new Set(
    slots.filter((s) => s.dataset.place === 'float').map((s) => s.dataset.id)
  );
  const savedFloats = new Set(
    (board.floats ?? []).map((f) => f.tile?.window).filter(Boolean)
  );
  if (domFloats.size !== savedFloats.size) return false;
  for (const id of domFloats) {
    if (!savedFloats.has(id)) return false;
  }
  const countCanvases = (tile, isRoot) => {
    if (!tile) return 0;
    let total = !isRoot && tile.kind === 'canvas' ? 1 : 0;
    for (const c of tile.children ?? []) total += countCanvases(c.tile ?? c, false);
    return total;
  };
  if (
    document.querySelectorAll('.canvas-tile.nested').length
    !== countCanvases(board.root, true)
  ) {
    return false;
  }
  if (board.root.kind === 'canvas' && board.root.viewport) {
    const vp = document.querySelector('.svelte-flow__viewport')?.style.transform ?? '';
    const m = new RegExp(
      'translate\\\\(([-\\\\d.]+)px,\\\\s*([-\\\\d.]+)px\\\\)'
      + '\\\\s*scale\\\\(([-\\\\d.]+)\\\\)'
    ).exec(vp);
    if (m) {
      const sv = board.root.viewport;
      if (
        Math.abs(parseFloat(m[1]) - sv.x) > 1.5
        || Math.abs(parseFloat(m[2]) - sv.y) > 1.5
        || Math.abs(parseFloat(m[3]) - sv.zoom) > 0.02
      ) {
        return false;
      }
    }
  }
  const knownBoards = new Set(
    (boards.entries ?? []).map((entry) => entry?.id).filter(Boolean)
  );
  for (const host of document.querySelectorAll('.window-host[data-window]')) {
    const key = host.dataset.window ?? '';
    const sep = key.indexOf(':');
    if (sep <= 0) continue;
    const bid = key.slice(0, sep);
    if (!knownBoards.has(bid)) continue;
    const wid = key.slice(sep + 1);
    const other = JSON.parse(localStorage.getItem('albedo.board.v3:' + bid) ?? 'null');
    if (!other?.windows || !Object.prototype.hasOwnProperty.call(other.windows, wid)) {
      return false;
    }
  }
  return true;
}"""

_PTY_READY = """() => {
  const screens = [...document.querySelectorAll(
    '.board-view .window-slot[data-type=pty] .pty-view .xterm-screen'
  )].filter((el) => !el.closest('.window-parking'));
  return screens.some((el) => el.getBoundingClientRect().width > 0);
}"""

_CANVAS_SETTLED = """() => new Promise((resolve) => {
  const read = () =>
    document.querySelector('.svelte-flow__viewport')?.style.transform ?? '';
  let last = read();
  let still = 0;
  let total = 0;
  const step = () => {
    const now = read();
    total += 1;
    if (now === last) still += 1;
    else { last = now; still = 0; }
    if (still >= 6 || total >= 180) return resolve(now);
    requestAnimationFrame(step);
  };
  requestAnimationFrame(step);
})"""

SHIFTED = dict(zip("1234567890-=[]\\;',./`", '!@#$%^&*()_+{}|:"<>?~', strict=True))
UNSHIFTED = {v: k for k, v in SHIFTED.items()}
PUNCTUATION = {
    "-": ("Minus", 189),
    "=": ("Equal", 187),
    "[": ("BracketLeft", 219),
    "]": ("BracketRight", 221),
    "\\": ("Backslash", 220),
    ";": ("Semicolon", 186),
    "'": ("Quote", 222),
    ",": ("Comma", 188),
    ".": ("Period", 190),
    "/": ("Slash", 191),
    "`": ("Backquote", 192),
    " ": ("Space", 32),
}
NAMED = {
    "ArrowLeft": 37,
    "ArrowUp": 38,
    "ArrowRight": 39,
    "ArrowDown": 40,
    "Backspace": 8,
    "Tab": 9,
    "Enter": 13,
    "Escape": 27,
    "Delete": 46,
    "Home": 36,
    "End": 35,
    "PageUp": 33,
    "PageDown": 34,
}
# Chrome on a Mac runs Cmd-A only as an editor command; the key alone selects nothing.
COMMANDS = {("a", META): "selectAll"}


def _apply_shift(k: str, mods: int) -> tuple[str, int]:
    if k in UNSHIFTED:
        return k, mods | SHIFT
    if mods & SHIFT and k in SHIFTED:
        return SHIFTED[k], mods
    if mods & SHIFT and len(k) == 1:
        return k.upper(), mods
    return k, mods


def _key_code_and_vk(k: str, base: str) -> tuple[str, int]:
    if k in NAMED:
        return k, NAMED[k]
    if base.isdigit():
        return f"Digit{base}", ord(base)
    if base.isalpha() and len(base) == 1:
        return f"Key{base.upper()}", ord(base.upper())
    if base in PUNCTUATION:
        return PUNCTUATION[base]
    raise ValueError(f"no key code for {k!r}")


def key_event(k: str, mods: int = 0, text: str | None = None) -> dict[str, Any]:
    """The CDP keyDown for k with modifiers, as a US keyboard sends it: a
    shifted symbol carries Shift and its own text, so key('1', SHIFT) is '!'."""
    k, mods = _apply_shift(k, mods)
    code, vk = _key_code_and_vk(k, UNSHIFTED.get(k, k))
    if text is None and not mods & (ALT | CTRL | META):
        text = "\r" if k == "Enter" else k if len(k) == 1 else None
    event: dict[str, Any] = {
        "key": k,
        "code": code,
        "windowsVirtualKeyCode": vk,
        "modifiers": mods,
    }
    if text:
        event |= {"type": "keyDown", "text": text, "unmodifiedText": text}
    else:
        event["type"] = "rawKeyDown"
    command = COMMANDS.get((k.lower() if len(k) == 1 else k, mods & ~SHIFT))
    if command:
        event["commands"] = [command]
    return event


def slug(label: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", label.lower()).strip("-")[:50] or "shot"


@dataclass
class Review:
    """One review run: its home, its processes, and the Chrome page on it."""

    name: str
    run: Path
    env: dict[str, str]
    url: str = ""
    page: Any = None
    browser: Any = None
    jobs: list[Any] = field(default_factory=list)
    _at: tuple[float, float] = (0, 0)
    lease: BinaryIO | None = None
    base: Path = field(default_factory=base_dir)
    cli: str = ""
    dpr: float = 1.0
    accessibility: bool = True
    gestures: GesturePacer = field(default_factory=GesturePacer)
    _web_started: bool = False
    _shots: int = 0

    @property
    def home(self) -> Path:
        return self.run / "home"

    async def js(self, source: str, *args: Any) -> Any:
        """Evaluate a function source on the page, passing args as JSON."""
        if args:
            source = f"() => ({source})(...{json.dumps(list(args))})"
        return await self.page.evaluate(source)

    async def frames(self, count: int = 2) -> None:
        """Wait for count browser animation frames to flush layout and paint."""
        await self.js(
            """(count) => new Promise((resolve) => {
              const step = (left) => {
                if (left <= 0) resolve(null);
                else requestAnimationFrame(() => step(left - 1));
              };
              step(count);
            })""",
            count,
        )

    async def wait_js(
        self,
        source: str,
        *args: Any,
        limit: float = 10.0,
        label: str = "browser condition",
    ) -> Any:
        """Evaluate predicate source on each animation frame until truthy."""
        limit_ms = max(1, int(limit * 1000))
        wrapper = (
            "() => new Promise((resolve, reject) => {"
            f" const fn = ({source}\n);"
            f" const args = {json.dumps(list(args))};"
            f" const end = performance.now() + {limit_ms};"
            " const tick = () => {"
            "   try {"
            "     const value = fn(...args);"
            "     if (value) return resolve({ ok: true, value });"
            "   } catch (error) {"
            "     return reject(error);"
            "   }"
            "   if (performance.now() >= end) return resolve({ ok: false });"
            "   requestAnimationFrame(tick);"
            " };"
            " tick();"
            "})"
        )
        outcome = await self.page.evaluate(wrapper, timeout=limit + 5.0)
        if not outcome["ok"]:
            raise TimeoutError(f"timed out waiting for {label}")
        return outcome["value"]

    # the page

    async def size(self, width: int, height: int) -> None:
        """Set the viewport; 760 px or less is the phone layout."""
        await self.page.cdp.send(
            "Emulation.setDeviceMetricsOverride",
            {
                "width": width,
                "height": height,
                # Another dpr comes from --force-device-scale-factor:
                # emulating it breaks WebGL canvases.
                "deviceScaleFactor": 0 if self.dpr != 1 else 1,
                "mobile": width <= 760,
            },
        )

    async def media(self, *, dark: bool = False, reduced_motion: bool = False) -> None:
        """Emulate prefers-color-scheme and prefers-reduced-motion. A theme
        chosen in settings or with palette('theme: …') is saved and wins over
        this until palette('theme: system')."""
        features = [
            {"name": "prefers-color-scheme", "value": "dark" if dark else "light"},
            {
                "name": "prefers-reduced-motion",
                "value": "reduce" if reduced_motion else "no-preference",
            },
        ]
        await self.page.cdp.send("Emulation.setEmulatedMedia", {"features": features})

    async def reload(self) -> None:
        await self.page.goto(self.url, wait="load")
        await self.wait_js(_PAGE_READY, limit=15.0, label="page ready")
        await self.frames(2)

    async def errors(self) -> list[str]:
        """Errors and rejections the page threw since it last loaded, and
        'stale tether: …' for each line the tethers' audit found drawn wrong
        at rest (see Tethers.svelte)."""
        return await self.page.evaluate(
            """() => [
              ...(window.__errs ?? []),
              ...(window.__albedoStale ?? []).map((s) =>
                `stale tether: ${s.differ.join(',')} at ${s.at}ms after ${s.reason}`
              ),
            ]"""
        )

    async def storage(self) -> dict[str, str]:
        return await self.page.evaluate(
            "() => Object.fromEntries("
            "Object.keys(localStorage).map((k) => [k, localStorage.getItem(k)]))"
        )

    async def restore(self, saved: dict[str, str], *, keep: Sequence[str] = ()) -> None:
        await self.js(
            """(s, keep) => {
              const kept = {};
              for (const k of keep) {
                const v = localStorage.getItem(k);
                if (v !== null) kept[k] = v;
              }
              localStorage.clear();
              for (const [k, v] of Object.entries({ ...s, ...kept })) {
                localStorage.setItem(k, v);
              }
            }""",
            saved,
            list(keep),
        )
        await self.reload()

    async def fresh(
        self, layout: str | None = "tiles", *, keep: Sequence[str] = ()
    ) -> None:
        """An empty board, in the layout given ('tiles' or 'canvas')."""
        await self.restore({}, keep=keep)
        if layout:
            await self.palette(f"layout: {layout}")

    async def load(self, scenario: str, *, keep: Sequence[str] = ()) -> None:
        """Put the page on a prepared board (see SCENARIOS). It replaces the
        localStorage, including unsent board notes, except keys listed in keep.
        Daemon history remains. Preference cookies are separate; use a new run
        for a fresh home."""
        kept = (
            await self.js(
                "(ks) => Object.fromEntries(ks.flatMap((k) => {"
                " const v = localStorage.getItem(k);"
                " return v === null ? [] : [[k, v]]; }))",
                list(keep),
            )
            if keep
            else {}
        )
        await self.restore({**(await self.built(scenario)), **kept})

    async def built(self, scenario: str) -> dict[str, str]:
        """The localStorage a scenario builds, cached per seed, web build
        and scenario source."""
        _, build = SCENARIOS[scenario]
        cache = self.base / "cache" / f"{scenario}.json"

        def read_cache() -> tuple[str, dict[str, str] | None]:
            stamp = hashlib.sha256()
            stamp.update(
                str((self.base / "seed/albedo.sqlite").stat().st_mtime_ns).encode()
            )
            stamp.update(Path(self.env["ALBEDO_WEB_DIST"], "index.html").read_bytes())
            stamp.update(inspect.getsource(build).encode())
            digest = stamp.hexdigest()
            if cache.exists():
                saved = json.loads(cache.read_text())
                if saved["stamp"] == digest:
                    return digest, saved["storage"]
            return digest, None

        digest, cached = await asyncio.to_thread(read_cache)
        if cached is not None:
            return cached
        viewport = await self.page.evaluate("() => [innerWidth, innerHeight]")
        await self.size(1440, 900)
        await build(self)
        await self.wait_js(_BOARD_SAVED, limit=10.0, label=f"{scenario} board save")
        await self.frames(2)
        cramped = [
            w
            for w in await self.windows()
            if w["shown"] and w["place"] == "tile" and min(w["box"][2:]) < LEAST
        ]
        cramped += [
            box
            for box in await self.page.evaluate(CANVAS_TILES)
            if min(box[2:]) < LEAST
        ]
        saved = await self.storage()
        await self.size(*viewport)
        if cramped:
            raise AssertionError(
                f"{scenario}: scenario tiles below the {LEAST}px minimum: {cramped}"
            )

        def write_cache() -> None:
            cache.parent.mkdir(exist_ok=True)
            cache.write_text(json.dumps({"stamp": digest, "storage": saved}))

        await asyncio.to_thread(write_cache)
        return saved

    # reading the board

    async def windows(self) -> list[dict[str, Any]]:
        """Every window on the active board: w (its name), id, type, place
        (tile, tab, group, canvas, float), shown (false for a hidden tab), selected, box
        [x, y, w, h] and head, a point on its title bar to drag by."""
        return await self.page.evaluate(WINDOWS)

    async def window(self, w: str) -> dict[str, Any]:
        return next(x for x in await self.windows() if x["w"] == w)

    async def layout(self) -> str | None:
        """The active board's tree, e.g.
        split-row(tabs(w1,w0),"research":split-row(w2,canvas(),w3))."""
        return await self.page.evaluate(LAYOUT)

    async def overlay(self) -> dict[str, Any]:
        """What a drag shows: the dock's hint and its preview box."""
        return await self.page.evaluate(OVERLAY)

    async def focused(self) -> dict[str, Any]:
        """The focused element: tag, class, label, the window it is in, box."""
        return await self.page.evaluate(FOCUSED)

    async def toast(self) -> str | None:
        """The board's status line (what the last command said) or its close
        note, if showing."""
        return await self.page.evaluate(
            "() => document.querySelector('.say, .close-note')"
            "?.textContent.trim() ?? null"
        )

    async def mark(self) -> None:
        """Tag every mounted window, so remounted() can tell which were made again."""
        await self.page.evaluate(
            "() => document.querySelectorAll('.window-host').forEach((h) => {"
            " if (h.firstElementChild) h.firstElementChild.__mark = true; })"
        )

    async def remounted(self) -> list[str]:
        """Windows mounted since mark(): moves should leave this empty."""
        return await self.page.evaluate(
            "() => [...document.querySelectorAll('.window-host')]"
            ".filter((h) => !h.firstElementChild?.__mark)"
            ".map((h) => h.dataset.window)"
        )

    # input

    async def raw(
        self,
        kind: str,
        x: float,
        y: float,
        *,
        buttons: int = 1,
        mods: int = 0,
        count: int = 1,
    ) -> None:
        """One CDP mouse event: mousePressed, mouseMoved or mouseReleased."""
        await self.page.cdp.send(
            "Input.dispatchMouseEvent",
            {
                "type": kind,
                "x": x,
                "y": y,
                "button": "left",
                "buttons": buttons,
                "clickCount": count,
                "modifiers": mods,
            },
        )

    async def click(self, x: float, y: float, *, mods: int = 0, count: int = 1) -> None:
        """Hover, then press and release like a hand: some controls ignore a
        click with no hover first or no gap between press and release.
        count=2 is a double click."""
        await self.raw("mouseMoved", x, y, buttons=0, mods=mods)
        await self.frames(2)
        for n in range(1, count + 1):
            await self.raw("mousePressed", x, y, mods=mods, count=n)
            await self.gestures.dwell(0.08)
            await self.raw("mouseReleased", x, y, buttons=0, mods=mods, count=n)
        await self.frames(2)

    async def pick(self, w: str) -> None:
        """Cmd-click a window's title bar, adding it to the picked set."""
        head = (await self.window(w))["head"]
        await self.click(*head, mods=META)

    async def drag(
        self,
        a: tuple[float, float],
        b: tuple[float, float],
        *,
        steps: int = 15,
        mods: int = 0,
        hold: float = 0.3,
    ) -> dict[str, Any]:
        """Press at a, glide to b, wait, release. Returns the overlay seen
        just before release."""
        await self.hold(a, mods=mods)
        seen = await self.probe(*b, steps=steps, mods=mods, wait=hold)
        await self.release(*b, mods=mods)
        return seen

    async def hold(self, a: tuple[float, float], *, mods: int = 0) -> None:
        """Press at a and start a carry. Then probe() to look and release() to drop."""
        await self.raw("mouseMoved", *a, buttons=0, mods=mods)
        await self.raw("mousePressed", *a, mods=mods)
        self._at = await self.gestures.glide(
            a,
            (a[0] + 10, a[1] + 10),
            steps=5,
            step_interval=0.03,
            emit=lambda gx, gy: self.raw("mouseMoved", gx, gy, mods=mods),
        )

    async def probe(
        self, x: float, y: float, *, steps: int = 6, mods: int = 0, wait: float = 0.35
    ) -> dict[str, Any]:
        """While holding: glide to (x, y) and return the overlay there."""
        self._at = await self.gestures.glide(
            self._at,
            (x, y),
            steps=steps,
            step_interval=0.03,
            emit=lambda gx, gy: self.raw("mouseMoved", gx, gy, mods=mods),
        )
        await self.gestures.dwell(wait)
        return await self.overlay()

    async def release(self, x: float, y: float, *, mods: int = 0) -> None:
        await self.raw("mouseReleased", x, y, buttons=0, mods=mods)
        await self.wait_js(
            "() => !document.querySelector('.board-view.carrying, .docking .preview')",
            label="drag release",
        )
        await self.frames(3)

    async def wheel(
        self,
        x: float,
        y: float,
        dx: float,
        dy: float,
        *,
        mods: int = 0,
        wait: float = 0.05,
    ) -> None:
        """Scroll at a point; on a canvas plain wheel pans and Ctrl zooms."""
        await self.page.cdp.send(
            "Input.dispatchMouseEvent",
            {
                "type": "mouseWheel",
                "x": x,
                "y": y,
                "deltaX": dx,
                "deltaY": dy,
                "modifiers": mods,
            },
        )
        await self.gestures.dwell(wait)

    async def key(self, k: str, mods: int = 0, *, text: str | None = None) -> None:
        """Press one key.

        Examples: `key('k', META)` is Cmd-K, `key('ArrowRight', ALT | SHIFT)`,
        `key('!')` or `key('1', SHIFT)` is ⇧1. Enter clicks a focused button.
        """
        down = key_event(k, mods, text)
        await self.page.cdp.send("Input.dispatchKeyEvent", down)
        up = {
            "type": "keyUp",
            **{
                n: down[n]
                for n in ("key", "code", "windowsVirtualKeyCode", "modifiers")
            },
        }
        await self.page.cdp.send("Input.dispatchKeyEvent", up)
        await self.frames(2)

    async def type(self, text: str) -> None:
        """Insert text at the focus, as a paste or an IME does."""
        await self.page.cdp.send("Input.insertText", {"text": text})

    async def blur(self) -> None:
        await self.page.evaluate("() => document.activeElement?.blur()")

    async def _open_palette(self) -> None:
        await self.blur()
        await self.key("k", META)
        await self.wait_js(
            "() => {"
            " const input = document.querySelector("
            "'dialog[aria-label=\"Command palette\"][open] input'"
            ");"
            " return !!input && document.activeElement === input;"
            "}",
            label="command palette open",
        )

    async def palette(self, command: str) -> str | None:
        """Run a command palette entry: Cmd-K, type, Enter. Returns what the
        board said back, if anything. palette('layout: canvas'),
        palette('theme: dark')."""
        await self._open_palette()
        await self.type(command)
        await self.wait_js(
            """(command) => {
              const dialog = document.querySelector(
                'dialog[aria-label="Command palette"][open]'
              );
              const input = dialog?.querySelector('input');
              if (!dialog || !input || input.value !== command) return false;
              if (dialog.querySelector('.none')?.textContent.includes('searching')) {
                return false;
              }
              return dialog.querySelectorAll('.item').length > 0;
            }""",
            command,
            label=f"palette match for {command!r}",
        )
        await self.key("Enter")
        await self.wait_js(
            "() => !document.querySelector("
            "'dialog[aria-label=\"Command palette\"][open]'"
            ")",
            label="command palette close",
        )
        await self.frames(2)
        return await self.toast()

    async def palette_items(self, query: str) -> list[str]:
        """The palette entries a query shows, without running one."""
        await self._open_palette()
        await self.type(query)
        await self.wait_js(
            """(query) => {
              const dialog = document.querySelector(
                'dialog[aria-label="Command palette"][open]'
              );
              const input = dialog?.querySelector('input');
              if (!dialog || !input || input.value !== query) return false;
              return !dialog.querySelector('.none')?.textContent.includes('searching');
            }""",
            query,
            label=f"palette results for {query!r}",
        )
        await self.frames(2)
        items = await self.page.evaluate(
            "() => [...document.querySelectorAll('.item .label')]"
            ".map((e) => e.textContent.trim())"
        )
        await self.key("Escape")
        await self.wait_js(
            "() => !document.querySelector("
            "'dialog[aria-label=\"Command palette\"][open]'"
            ")",
            label="command palette close",
        )
        return items

    async def open_chat(self, name: str) -> None:
        """Click a chat's row in the sidebar by its name."""
        point = await self.js(
            """(name) => {
              const b = [...document.querySelectorAll('aside .row .main')].find(
                (b) => b.querySelector('.name').textContent.replace('★', '').trim()
                  === name
              );
              if (!b) return null;
              b.scrollIntoView({ block: 'center' });
              const r = b.getBoundingClientRect();
              return [r.x + 40, r.y + r.height / 2];
            }""",
            name,
        )
        if point is None:
            raise LookupError(f"no sidebar row named {name!r}")
        await self.click(*point)
        await self.wait_js(
            """(name) => {
              const focus = document.querySelector('.focus');
              if (
                focus?.getAttribute('aria-label') === name
                && focus.querySelector('.thread:not(.waiting)')
              ) {
                return true;
              }
              return [...document.querySelectorAll(
                '.board-view .window-slot[data-type=session]'
              )].some((slot) => {
                if (slot.closest('.window-parking') || !slot.checkVisibility()) {
                  return false;
                }
                const title = slot.querySelector('header h2')?.getAttribute('title')
                  ?? '';
                return (
                  (title === name || title.startsWith(name + ' in '))
                  && !!slot.querySelector('.thread:not(.waiting)')
                );
              });
            }""",
            name,
            label=f"chat {name!r} ready",
        )
        await self.frames(2)

    async def say(self, w: str, text: str) -> None:
        """Type into a chat window's composer and send it."""
        window = await self.window(w)
        await self.js(
            "(id) => document.querySelector("
            '`.window-slot[data-id="${CSS.escape(id)}"] .editor`'
            ").focus()",
            window["id"],
        )
        await self.type(text)
        if text.strip():
            await self.wait_js(
                "(id) => {"
                " const el = document.querySelector("
                '`.window-slot[data-id="${CSS.escape(id)}"] .editor`'
                " );"
                " return !!el && el.textContent.trim().length > 0;"
                "}",
                window["id"],
                label="composer text",
            )
        await self.key("Enter")
        await self.wait_js(
            "(id) => {"
            " const el = document.querySelector("
            '`.window-slot[data-id="${CSS.escape(id)}"] .editor`'
            " );"
            " return !!el && el.textContent.trim() === '';"
            "}",
            window["id"],
            label="composer submit",
        )
        await self.frames(2)

    async def rename_at(self, x: float, y: float, name: str) -> None:
        """Double-click a name (a section, a tab, a group) and type a new one;
        '' clears it."""
        await self.click(x, y, count=2)
        await self.wait_js(
            "() => !!document.activeElement?.matches('input.name-field')",
            label="rename input focus",
        )
        await self.key("a", META)
        if name:
            await self.type(name)
        else:
            await self.key("Backspace")
        await self.key("Enter")
        await self.wait_js(
            "() => !document.querySelector('input.name-field')",
            label="rename commit",
        )
        await self.frames(2)

    async def group(self, name: str = "") -> None:
        """Alt-G: make the picked windows a section, named name."""
        await self.key("g", ALT)
        await self.wait_js(
            "() => !!document.activeElement?.matches('input.name-field')",
            label="section name input focus",
        )
        if name:
            await self.type(name)
        await self.key("Enter")
        await self.wait_js(
            "() => !document.querySelector('input.name-field')",
            label="section name commit",
        )
        await self.frames(2)
        await self.blur()

    async def scroll(self, w: str, top: float | None = None) -> list[int]:
        """A chat window's [scrollTop, scrollHeight, clientHeight]; sets
        scrollTop first when given."""
        window = await self.window(w)
        return await self.js(
            """(id, top) => {
              const sel = `.window-slot[data-id="${CSS.escape(id)}"] .scroller`;
              const e = document.querySelector(sel);
              if (top !== null) e.scrollTop = top;
              return [e.scrollTop, e.scrollHeight, e.clientHeight].map(Math.round);
            }""",
            window["id"],
            top,
        )

    async def note(self, passage: str, body: str, *, nth: int = 0) -> str:
        """Select the nth passage of chat text that contains passage, leave a
        note on it with body, and return the new note's window name."""
        # A focused composer reads as typing, and selecting elsewhere offers no note.
        await self.blur()
        found = await self.js(
            """(passage, nth) => {
              let seen = 0;
              const scrollers = document.querySelectorAll(
                '.window-slot[data-type=session] .scroller'
              );
              for (const sc of scrollers) {
                const walk = document.createTreeWalker(sc, NodeFilter.SHOW_TEXT);
                let n;
                while ((n = walk.nextNode())) {
                  const i = n.textContent.indexOf(passage);
                  if (i < 0 || seen++ !== nth) continue;
                  n.parentElement.scrollIntoView({ block: 'center' });
                  const r = document.createRange();
                  r.setStart(n, i);
                  r.setEnd(n, i + passage.length);
                  getSelection().removeAllRanges();
                  getSelection().addRange(r);
                  return true;
                }
              }
              return false;
            }""",
            passage,
            nth,
        )
        if not found:
            raise LookupError(f"no chat text {passage!r}")
        try:
            button = await self.wait_js(
                """() => {
                  const b = document.querySelector('.selection-note')
                    ?.getBoundingClientRect();
                  return b && b.width > 0
                    ? [b.x + b.width / 2, b.y + b.height / 2]
                    : null;
                }""",
                limit=5.0,
                label="selection note button",
            )
        except TimeoutError:
            raise LookupError("selecting chat text offered no note button") from None
        existing = await self.windows()
        before = {w["w"] for w in existing}
        before_ids = [w["id"] for w in existing]
        await self.click(*button)
        await self.wait_js(
            """(beforeIds) => {
              const el = document.activeElement;
              if (!el || el.tagName !== 'TEXTAREA') return false;
              const slot = el.closest('.window-slot[data-type=note]');
              return !!slot && !beforeIds.includes(slot.dataset.id);
            }""",
            before_ids,
            label="new note editor focus",
        )
        await self.type(body)
        await self.key("Escape")
        await self.blur()
        return next(w["w"] for w in await self.windows() if w["w"] not in before)

    async def dock_note(self, w: str, x: float, y: float) -> str | None:
        """Carry a floating note by its header to (x, y); let go over a canvas
        and it joins it. Another float under the point takes the drop instead.
        Returns where it ended up (float, canvas)."""
        window = await self.window(w)
        grip = await self.js(
            """(id) => {
              const sel = `.window-slot[data-id="${CSS.escape(id)}"]`;
              const n = document.querySelector(sel);
              const a = n.querySelector('.about').getBoundingClientRect();
              const d = n.querySelector('.dismiss').getBoundingClientRect();
              return [(a.right + d.left) / 2, d.y + d.height / 2];
            }""",
            window["id"],
        )
        await self.drag(tuple(grip), (x, y), steps=12)
        return (await self.window(w))["place"]

    # pictures

    async def shot(self, label: str, *, show: bool = False) -> str:
        """Save a screenshot under the run's shots/ and return its path;
        show_image(path) to look."""
        return await self.clip(None, label, show=show)

    async def clip(
        self,
        box: list[float] | tuple[float, ...] | None,
        label: str,
        *,
        scale: float = 1,
        show: bool = False,
    ) -> str:
        """Save a region [x, y, w, h] (None: the viewport) at scale, return its path."""
        params: dict[str, Any] = {"format": "png"}
        if box is not None:
            x, y, w, h = box
            params["clip"] = {"x": x, "y": y, "width": w, "height": h, "scale": scale}
        data = await self.page.cdp.send("Page.captureScreenshot", params)
        self._shots += 1
        path = self.run / "shots" / f"{self._shots:04d}-{slug(label)}.png"
        path.write_bytes(base64.b64decode(data["data"]))
        if show:
            tools.show_image(str(path))
        return str(path)

    # ending

    async def stop(self) -> list[str]:
        """Attempt every cleanup stage. Raise on failure or observed leftovers.

        An empty result means owned handles closed and the home scan was empty,
        not that the scan independently discovered browser processes.
        """
        cleanup = asyncio.create_task(self._stop())
        try:
            return await asyncio.shield(cleanup)
        except asyncio.CancelledError:
            await cleanup
            raise

    async def _stop_cli_services(self, failures: list[Exception]) -> None:
        stop_cli = self.cli or CLI
        if not (self._web_started and await asyncio.to_thread(Path(stop_cli).is_file)):
            return
        for command in ("web", "daemon"):
            try:
                await tools.run(
                    stop_cli, command, "--stop", env=self.env, timeout=60
                ).text(check=True)
            except Exception as error:  # noqa: BLE001
                failures.append(error)

    async def _stop_jobs(self, failures: list[Exception]) -> None:
        for job in self.jobs:
            try:
                ending = await job.stop()
                if not ending.gone:
                    failures.append(RuntimeError(ending.report()))
            except Exception as error:  # noqa: BLE001
                failures.append(error)

    async def _reap_home(self, failures: list[Exception]) -> list[str]:
        try:
            remaining = await reap(self.home)
        except Exception as error:  # noqa: BLE001
            failures.append(error)
            return []
        if remaining:
            failures.append(
                RuntimeError(f"home-matching processes remain: {remaining}")
            )
        return remaining

    async def _stop(self) -> list[str]:
        failures: list[Exception] = []
        if self.browser is not None:
            try:
                await self.browser.close()
            except Exception as error:  # noqa: BLE001
                failures.append(error)
        await self._stop_cli_services(failures)
        await self._stop_jobs(failures)
        remaining = await self._reap_home(failures)
        if failures:
            raise ExceptionGroup(f"review cleanup incomplete: {self.run}", failures)
        (self.run / ".active").unlink(missing_ok=True)
        if self.lease is not None:
            self.lease.close()
            self.lease = None
        return remaining


async def processes(home: Path) -> list[str]:
    """Home-matching process observations. Scan failure raises."""
    return await asyncio.to_thread(home_processes, home)


async def reap(home: Path) -> list[str]:
    return await asyncio.to_thread(reap_home, home)


async def build(dist: Path | str | None = None) -> Path:
    """Build the web client into dist (never web/dist, which `albedo web`
    serves to dawn)."""
    target = Path(dist) if dist is not None else base_dir() / "dist"
    if target.resolve() == (ROOT / "web/dist").resolve():
        raise ValueError("build into a directory of your own, not web/dist")
    deps = web_deps_argv()
    if deps is not None:
        await tools.run(*deps, cwd=str(ROOT), timeout=600).text(check=True)
    job = tools.run(*web_build(target), cwd=str(ROOT), timeout=600)
    await job.text(check=True)
    return target


async def _disable_accessibility(page: Any) -> None:
    for state in page._sessions.values():
        await state.cdp.send("Accessibility.disable", {})


async def open_browser(
    ui: Review,
    *,
    width: int = 1440,
    height: int = 900,
    dark: bool = False,
    reduced_motion: bool = False,
    accessibility: bool | None = None,
    dpr: float | None = None,
    browser_args: Sequence[str] = (),
) -> None:
    if ui.browser is not None:
        await ui.browser.close()
        ui.browser = None
        ui.page = None
    if accessibility is not None:
        ui.accessibility = accessibility
    if dpr is not None:
        ui.dpr = dpr
    extra = list(browser_args)
    if ui.dpr != 1 and not any(
        a.startswith("--force-device-scale-factor") for a in extra
    ):
        extra.append(f"--force-device-scale-factor={ui.dpr:g}")
    ui.browser = (
        await tools.browser.spawn(args=extra) if extra else await tools.browser.spawn()
    )
    ui.page = await ui.browser.new_page()
    if not ui.accessibility:
        await _disable_accessibility(ui.page)
    await ui.page.cdp.send("Page.addScriptToEvaluateOnNewDocument", {"source": ERRORS})
    await ui.size(width, height)
    await ui.media(dark=dark, reduced_motion=reduced_motion)
    await ui.reload()


async def start(
    name: str,
    *,
    width: int = 1440,
    height: int = 900,
    dark: bool = False,
    reduced_motion: bool = False,
    dist: Path | str | None = None,
    base: Path | str | None = None,
    accessibility: bool = True,
    dpr: float = 1.0,
    browser_args: Sequence[str] = (),
    unique: bool = False,
) -> Review:
    """Start a review run named name on a fresh copy of the seed home: the
    fake model, `albedo web` (which boots the daemon) and a Chrome page on it.
    dist is the web build to serve; seed.py's when None. accessibility=False
    keeps Blink from building an accessibility tree, which skews measurements."""
    resolved_base = base_dir(base)
    seed = resolved_base / "seed"
    if not (seed / "albedo.sqlite").exists():
        raise FileNotFoundError(
            f"no seed home in {seed}: python3 test/manual/ux/seed.py"
        )
    cli = cli_path(resolved_base)
    lease = acquire_base(resolved_base, exclusive=False)
    try:
        chosen = name
        if unique and (resolved_base / "runs" / chosen).exists():
            suffix = 2
            while (resolved_base / "runs" / f"{name}-{suffix:03d}").exists():
                suffix += 1
            chosen = f"{name}-{suffix:03d}"
        run = reserve_run(resolved_base, chosen)
    except BaseException:
        lease.close()
        raise
    env = {
        **daemon_env(
            run / "home", str(resolved_base / "daemon/albedo-daemon"), os.getpid()
        ),
        "ALBEDO_WEB_DIST": str(dist or resolved_base / "dist"),
    }
    ui = Review(
        chosen,
        run,
        env,
        lease=lease,
        base=resolved_base,
        cli=cli,
        dpr=dpr,
        accessibility=accessibility,
    )
    try:
        (run / "shots").mkdir()
        shutil.copytree(
            seed,
            run / "home",
            ignore=shutil.ignore_patterns(
                "daemon.*", "launcher.lock", "web*", "run", "backups", "*.sock"
            ),
        )
        argv, extra = fake_model_argv()
        fake = tools.run("python3", *argv, env={**env, **extra}, timeout=86400)
        ui.jobs.append(fake)
        async with asyncio.timeout(30):
            line = await fake.wait_for("http://")
        url = re.search(r"http://\S+", line)
        assert url
        # the seed's fake model is gone; point the home at this run's
        config = json.loads((seed / "config.json").read_text())
        old = config["providers"]["ux"]["baseUrl"]
        for file in ("config.json", "creds.json"):
            path = ui.home / file
            path.write_text(path.read_text().replace(old, url.group(0)))
        # Exits once the server is up; reading it keeps its end from waking the
        # session.
        web = tools.run(cli, "web", "--no-open", "--port", "0", env=env, timeout=180)
        ui.jobs.append(web)
        ui._web_started = True
        link = re.search(r"https?://\S+", await web.text(check=True))
        assert link
        ui.url = link.group(0)
        await open_browser(
            ui,
            width=width,
            height=height,
            dark=dark,
            reduced_motion=reduced_motion,
            accessibility=accessibility,
            dpr=dpr,
            browser_args=browser_args,
        )
    except BaseException as error:
        try:
            await ui.stop()
        except Exception as cleanup_error:  # noqa: BLE001
            error.add_note(f"Cleanup also failed for {run}: {cleanup_error}")
        raise
    else:
        return ui


Build = Callable[[Review], Awaitable[None]]
SCENARIOS: dict[str, tuple[str, Build]] = {}


def scenario(name: str, description: str) -> Callable[[Build], Build]:
    """Register a board that load(name) builds through the UI, like a person would."""

    def register(build: Build) -> Build:
        SCENARIOS[name] = (description, build)
        return build

    return register


def scenarios() -> dict[str, str]:
    """Each scenario's name and what its board holds."""
    return {name: description for name, (description, _) in SCENARIOS.items()}


@scenario(
    "tiles-basic",
    "tiles: w0 markdown, code and tables, w1 a very long chat,"
    " w2 tools and file edits, w3 a terminal.",
)
async def tiles_basic(ui: Review) -> None:
    await ui.fresh()
    for name in (
        "markdown, code and tables",
        "a very long chat",
        "tools and file edits",
    ):
        await ui.open_chat(name)
    await ui.blur()
    await ui.key("t")
    await ui.wait_js(_PTY_READY, label="terminal ready")
    await ui.frames(2)


@scenario(
    "sections",
    "tiles: tabs (w1 hello chat, w0 markdown) over a section named 'research' holding"
    " w2 a very long chat, an empty canvas tile and w3 tools and file edits.",
)
async def sections(ui: Review) -> None:
    await ui.fresh()
    for name in (
        "markdown, code and tables",
        "hello chat",
        "a very long chat",
        "tools and file edits",
    ):
        await ui.open_chat(name)
    await ui.blur()
    await ui.pick("w2")
    await ui.pick("w3")
    await ui.group("research")
    w0, w1 = await ui.window("w0"), await ui.window("w1")
    await ui.drag(tuple(w1["head"]), (w0["head"][0] + 60, w0["head"][1]))
    await ui.click(*(await ui.window("w2"))["head"])
    await ui.palette("new canvas beside this window")
    await ui.blur()


@scenario(
    "canvas-groups",
    "canvas: a group named 'pair' (w0 markdown, w1 hello chat), w2 a very long chat and"
    " w3 tools alone, and w4 a note tied to a passage in w2, placed over the group.",
)
async def canvas_groups(ui: Review) -> None:
    await ui.fresh("canvas")
    for name in (
        "markdown, code and tables",
        "hello chat",
        "a very long chat",
        "tools and file edits",
    ):
        await ui.open_chat(name)
    await ui.blur()
    await ui.key("!")
    await ui.js(_CANVAS_SETTLED)
    await ui.pick("w0")
    await ui.pick("w1")
    await ui.group("pair")
    await ui.note("passages can scroll far", "is this the right place for it?")
    await ui.key("!")
    await ui.js(_CANVAS_SETTLED)


@scenario(
    "notes-long",
    "tiles: w0 a very long chat beside a canvas tile with four notes on it, tied to"
    " parts 1, 2, 15 and 30 of w0; scrolled to the end, all four lines pile up"
    " at w0's edge.",
)
async def notes_long(ui: Review) -> None:
    await ui.fresh()
    await ui.open_chat("a very long chat")
    await ui.blur()
    await ui.click(*(await ui.window("w0"))["head"])
    await ui.palette("new canvas beside this window")
    await ui.blur()
    x, y, width, height = (await ui.page.evaluate(CANVAS_TILES))[0]
    for n, part in enumerate(("part 1", "part 2", "part 15", "part 30")):
        note = await ui.note(part, f"note on {part}")
        # the grip sits near a note's right edge; clear of the floats still waiting
        await ui.dock_note(note, x + width - 40, y + height * (0.15 + 0.22 * n))
    await ui.scroll("w0", 10**6)


@scenario(
    "dense",
    "tiles, crowded: w0-w6 seven chats (hello, markdown, long, tools, failing,"
    " short one, short two) and w7 a terminal, opened one after another.",
)
async def dense(ui: Review) -> None:
    await ui.fresh()
    for name in (
        "hello chat",
        "markdown, code and tables",
        "a very long chat",
        "tools and file edits",
        "a failing turn",
        "short one",
        "short two",
    ):
        await ui.open_chat(name)
    await ui.blur()
    await ui.key("t")
    await ui.wait_js(_PTY_READY, label="terminal ready")
    await ui.frames(2)


@scenario(
    "boards-and-empty",
    "three boards: board 1 empty tiles, board 2 with w0 hello chat,"
    " board 3 an empty canvas (the active one).",
)
async def boards_and_empty(ui: Review) -> None:
    await ui.fresh()
    await ui.palette("new board")
    await ui.open_chat("hello chat")
    await ui.blur()
    await ui.palette("new board")
    await ui.palette("layout: canvas")
