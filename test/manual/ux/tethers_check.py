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

import asyncio
import traceback
from collections.abc import Awaitable, Callable

import kit

# scenario: the long chat's window and a note tied into it
BOARDS = {"notes-long": ("w0", "w1"), "canvas-groups": ("w2", "w4")}
STALE = "stale tether:"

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


async def steps(
    ui: kit.Review, chat: str, note: str
) -> list[tuple[str, Callable[[], Awaitable[None]]]]:
    """Each flow as (name, async function), in the order they run."""
    chat_id = (await ui.window(chat))["id"]
    note_id = (await ui.window(note))["id"]

    async def passage(text: str) -> list[float]:
        point = await ui.js(PASSAGE, chat_id, text)
        assert point, f"no chat text {text!r}"
        return point

    async def tie(text: str | None) -> None:
        grip = await ui.js(GRIP, note_id)
        where = await passage(text) if text else [grip[0] + 40, grip[1] + 160]
        await asyncio.sleep(0.2)
        await ui.drag((grip[0], grip[1]), (where[0], where[1]), steps=12)

    async def pile() -> None:
        point = await ui.js(PILE)
        if point:
            await ui.click(*point)

    async def pan() -> None:
        await ui.wheel(*await centre(), 120, 80)
        await ui.wheel(*await centre(), -200, -120)

    async def centre() -> tuple[float, float]:
        x, y, w, h = await ui.js(
            "() => { const r = document.querySelector('.canvas-tile')"
            ".getBoundingClientRect(); return [r.x, r.y, r.width, r.height]; }"
        )
        return x + w / 2, y + h / 2

    async def zoom() -> None:
        await ui.wheel(*await centre(), 0, -240, mods=kit.META)
        await ui.palette("zoom to 100%")

    async def stream() -> None:
        await ui.say(chat, "slow please")
        await asyncio.sleep(5)

    async def move_chat() -> None:
        head = (await ui.window(chat))["head"]
        await ui.drag(tuple(head), (head[0] + 60, head[1] + 40), steps=10)
        await ui.click(*(await ui.window(chat))["head"])
        await ui.key("ArrowRight", kit.ALT | kit.SHIFT)
        await ui.key("ArrowDown", kit.ALT | kit.SHIFT)

    async def dismiss_and_undo() -> None:
        await ui.js(
            "(id) => document.querySelector("
            '`.window-slot[data-id="${CSS.escape(id)}"] .dismiss`).click()',
            note_id,
        )
        await asyncio.sleep(0.8)
        await ui.palette("undo layout change")

    async def boards() -> None:
        await ui.palette("new board")
        await asyncio.sleep(1)
        await ui.palette("previous board")

    async def sizes() -> None:
        await ui.size(1000, 700)
        await asyncio.sleep(1)
        await ui.size(1440, 900)

    async def theme() -> None:
        await ui.palette("theme: dark")
        await ui.palette("theme: light")
        await ui.palette("theme: system")

    async def text_zoom() -> None:
        await ui.click(*(await ui.window(chat))["head"])
        await ui.palette("zoom window in")
        await ui.palette("zoom window in")
        await ui.palette("window zoom to 100%")

    async def layouts() -> None:
        await ui.palette("layout: canvas")
        await asyncio.sleep(1)
        await ui.palette("layout: tiles")

    async def scroll(top: float) -> None:
        await ui.scroll(chat, top)

    return [
        ("scroll to the top", lambda: scroll(0)),
        ("scroll to the bottom", lambda: scroll(10**6)),
        ("click a pile", pile),
        ("tie to a passage", lambda: tie("part 3")),
        ("re-tie to another passage", lambda: tie("part 20")),
        ("tie loose and back", lambda: _loose_then(tie)),
        ("pan the canvas", pan),
        ("zoom the canvas", zoom),
        ("stream a reply in the tied chat", stream),
        ("move the chat window", move_chat),
        ("text zoom the chat window", text_zoom),
        ("close a note and undo", dismiss_and_undo),
        ("switch board and back", boards),
        ("resize the window", sizes),
        ("switch theme", theme),
        ("layout canvas and back to tiles", layouts),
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
        await asyncio.sleep(1.5)
        drawn = await ui.js(DRAWN)
        assert drawn, f"{scenario}: no tether is drawn, so nothing would be checked"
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
            await asyncio.sleep(0.8)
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
