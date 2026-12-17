"""Drive the flows that move a tether's target and fail when a line goes stale.

Tethers draw only on change (see Tethers.svelte), so something that moves a
line without waking a frame leaves it wrong. start() sets the audit flag, and
the tethers compare, every 500 ms at rest, what they draw with what a fresh
frame would; each miss lands in errors() as "stale tether: ...". This runs
the flows that could cause one on two boards and checks errors() after each::

    import sys; sys.path.insert(0, "test/manual/ux"); import kit, tethers_check
    ui = await kit.start("tethers", dist=...)
    await tethers_check.check(ui)  # prints per step, raises if any went stale
    print(await ui.stop())
"""

import sys
import traceback
from collections.abc import Awaitable, Callable
from pathlib import Path

import kit

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from manual.bench.timing import await_window

# scenario: the long chat's window and a note tied into it
BOARDS = {"notes-long": ("w0", "w1"), "canvas-groups": ("w2", "w4")}
STALE = "stale tether:"
AUDIT_WINDOW_S = 0.8

GRIP = """(id) => {
  const sel = `.window-slot[data-id="${CSS.escape(id)}"] .grip`;
  const g = document.querySelector(sel).getBoundingClientRect();
  return [g.x + g.width / 2, g.y + g.height / 2];
}"""
PASSAGE = """(id, text) => {
  const sel = `.window-slot[data-id="${CSS.escape(id)}"] .scroller`;
  const sc = document.querySelector(sel);
  const walk = document.createTreeWalker(sc, NodeFilter.SHOW_TEXT);
  let n;
  while ((n = walk.nextNode())) {
    const i = n.textContent.indexOf(text);
    if (i < 0) continue;
    n.parentElement.scrollIntoView({ block: 'center' });
    const r = document.createRange();
    r.setStart(n, i);
    r.setEnd(n, i + text.length);
    const b = r.getBoundingClientRect();
    return [b.x + b.width / 2, b.y + b.height / 2];
  }
  return null;
}"""
PILE = """() => {
  const c = document.querySelector('.tethers .reach .count')
    ?.getBoundingClientRect();
  return c ? [c.x + c.width / 2, c.y + c.height / 2] : null;
}"""
DRAWN = "() => document.querySelectorAll('.tethers path:not(.preview)').length"


class _TetherFlows:
    def __init__(self, ui: kit.Review, chat: str, chat_id: str, note_id: str) -> None:
        self.ui = ui
        self.chat = chat
        self.chat_id = chat_id
        self.note_id = note_id

    async def passage(self, text: str) -> list[float]:
        point = await self.ui.js(PASSAGE, self.chat_id, text)
        assert point, f"no chat text {text!r}"
        return point

    async def tie(self, text: str | None) -> None:
        grip = await self.ui.js(GRIP, self.note_id)
        where = await self.passage(text) if text else [grip[0] + 40, grip[1] + 160]
        await self.ui.frames(2)
        await self.ui.drag((grip[0], grip[1]), (where[0], where[1]), steps=12)

    async def pile(self) -> None:
        point = await self.ui.js(PILE)
        if point:
            await self.ui.click(*point)

    async def centre(self) -> tuple[float, float]:
        x, y, w, h = await self.ui.js(
            "() => { const r = document.querySelector('.canvas-tile')"
            ".getBoundingClientRect(); return [r.x, r.y, r.width, r.height]; }"
        )
        return x + w / 2, y + h / 2

    async def pan(self) -> None:
        await self.ui.wheel(*await self.centre(), 120, 80)
        await self.ui.wheel(*await self.centre(), -200, -120)

    async def zoom(self) -> None:
        await self.ui.wheel(*await self.centre(), 0, -240, mods=kit.META)
        await self.ui.palette("zoom to 100%")

    async def stream(self) -> None:
        await self.ui.say(self.chat, "slow please")
        await self.ui.wait_js(
            """(id) => {
              const rows = [...document.querySelectorAll(
                `.window-slot[data-id="${CSS.escape(id)}"] .rows > .row`
              )];
              for (let i = rows.length - 1; i >= 0; i--) {
                if (rows[i].textContent?.includes('slow please')) {
                  const reply = rows[i + 1];
                  return !!reply && (reply.textContent?.length ?? 0) >= 300;
                }
              }
              return false;
            }""",
            self.chat_id,
            limit=20.0,
            label="streaming reply growth",
        )
        await self.ui.frames(2)

    async def move_chat(self) -> None:
        head = (await self.ui.window(self.chat))["head"]
        await self.ui.drag(tuple(head), (head[0] + 60, head[1] + 40), steps=10)
        await self.ui.click(*(await self.ui.window(self.chat))["head"])
        await self.ui.key("ArrowRight", kit.ALT | kit.SHIFT)
        await self.ui.key("ArrowDown", kit.ALT | kit.SHIFT)

    async def dismiss_and_undo(self) -> None:
        await self.ui.js(
            "(id) => document.querySelector("
            '`.window-slot[data-id="${CSS.escape(id)}"] .dismiss`).click()',
            self.note_id,
        )
        await self.ui.wait_js(
            """(id) => ![...document.querySelectorAll(
              `.board-view .window-slot[data-id="${CSS.escape(id)}"]`
            )].some((s) => !s.closest('.window-parking'))""",
            self.note_id,
            label="note dismissed",
        )
        await self.ui.frames(2)
        await self.ui.palette("undo layout change")
        await self.ui.wait_js(
            """(id) => [...document.querySelectorAll(
              `.board-view .window-slot[data-id="${CSS.escape(id)}"]`
            )].some((s) => !s.closest('.window-parking'))""",
            self.note_id,
            label="note restored",
        )
        await self.ui.frames(2)

    async def boards(self) -> None:
        before = await self.ui.js(
            "() => JSON.parse(localStorage.getItem('albedo.boards.v1') ?? '{}').active"
        )
        await self.ui.palette("new board")
        await self.ui.wait_js(
            "(before) => JSON.parse("
            "localStorage.getItem('albedo.boards.v1') ?? '{}'"
            ").active !== before",
            before,
            label="new board active",
        )
        await self.ui.frames(2)
        await self.ui.palette("previous board")
        await self.ui.wait_js(
            "(before) => JSON.parse("
            "localStorage.getItem('albedo.boards.v1') ?? '{}'"
            ").active === before",
            before,
            label="previous board active",
        )
        await self.ui.frames(2)

    async def sizes(self) -> None:
        await self.ui.size(1000, 700)
        await self.ui.wait_js(
            "() => innerWidth === 1000 && innerHeight === 700",
            label="viewport 1000x700",
        )
        await self.ui.frames(5)
        await self.ui.size(1440, 900)
        await self.ui.wait_js(
            "() => innerWidth === 1440 && innerHeight === 900",
            label="viewport 1440x900",
        )
        await self.ui.frames(5)

    async def theme(self) -> None:
        await self.ui.palette("theme: dark")
        await self.ui.palette("theme: light")
        await self.ui.palette("theme: system")

    async def text_zoom(self) -> None:
        await self.ui.click(*(await self.ui.window(self.chat))["head"])
        await self.ui.palette("zoom window in")
        await self.ui.palette("zoom window in")
        await self.ui.palette("window zoom to 100%")

    async def layouts(self) -> None:
        await self.ui.palette("layout: canvas")
        await self.ui.wait_js(
            "() => !!document.querySelector('.board-view:not(.tiled)')",
            label="canvas layout",
        )
        await self.ui.frames(5)
        await self.ui.palette("layout: tiles")
        await self.ui.wait_js(
            "() => !!document.querySelector('.board-view.tiled')",
            label="tiles layout",
        )
        await self.ui.frames(5)

    async def scroll(self, top: float) -> None:
        await self.ui.scroll(self.chat, top)


async def steps(
    ui: kit.Review, chat: str, note: str
) -> list[tuple[str, Callable[[], Awaitable[None]]]]:
    """Each flow as (name, async function), in the order they run."""
    chat_id = (await ui.window(chat))["id"]
    note_id = (await ui.window(note))["id"]
    flow = _TetherFlows(ui, chat, chat_id, note_id)
    return [
        ("scroll to the top", lambda: flow.scroll(0)),
        ("scroll to the bottom", lambda: flow.scroll(10**6)),
        ("click a pile", flow.pile),
        ("tie to a passage", lambda: flow.tie("part 3")),
        ("re-tie to another passage", lambda: flow.tie("part 20")),
        ("tie loose and back", lambda: _loose_then(flow.tie)),
        ("pan the canvas", flow.pan),
        ("zoom the canvas", flow.zoom),
        ("stream a reply in the tied chat", flow.stream),
        ("move the chat window", flow.move_chat),
        ("text zoom the chat window", flow.text_zoom),
        ("close a note and undo", flow.dismiss_and_undo),
        ("switch board and back", flow.boards),
        ("resize the window", flow.sizes),
        ("switch theme", flow.theme),
        ("layout canvas and back to tiles", flow.layouts),
    ]


async def _loose_then(tie: Callable[[str | None], Awaitable[None]]) -> None:
    await tie(None)
    await tie("part 8")


async def check(ui: kit.Review, boards: dict[str, tuple[str, str]] = BOARDS) -> None:
    """Run every flow on every board, printing each step and failing on stale ones."""
    failed: list[str] = []
    for scenario, (chat, note) in boards.items():
        await ui.load(scenario)
        await ui.size(1440, 900)
        await ui.wait_js(
            "() => innerWidth === 1440 && innerHeight === 900",
            label=f"{scenario} viewport",
        )
        drawn = await ui.wait_js(DRAWN, limit=10.0, label=f"{scenario} tethers drawn")
        assert drawn, f"{scenario}: no tether is drawn, so nothing would be checked"
        # Let Tethers.svelte's 500 ms resting audit tick once before baseline `seen`.
        await await_window(AUDIT_WINDOW_S)
        seen = len(await ui.errors())
        for name, flow in await steps(ui, chat, note):
            label = f"{scenario}: {name}"
            try:
                await flow()
            except Exception:  # noqa: BLE001
                failed.append(
                    f"{label}: could not run\n{traceback.format_exc(limit=3)}"
                )
                print(f"FAIL {label} (could not run)")
                continue
            await await_window(AUDIT_WINDOW_S)
            news = (await ui.errors())[seen:]
            seen += len(news)
            stale = [e for e in news if e.startswith(STALE)]
            print(
                f"{'FAIL' if stale else 'ok  '} {label} ({await ui.js(DRAWN)} paths)",
                *stale,
                sep="\n     " if stale else "",
            )
            failed += [f"{label}: {e}" for e in stale]
    if failed:
        raise AssertionError("tethers went stale or flows broke:\n" + "\n".join(failed))
