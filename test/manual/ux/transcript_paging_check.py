"""Verify visible transcript rows hold while older pages load and replies arrive."""

import asyncio

from kit import Review
from seed import Daemon

PAGE_BACK = r"""
(async () => {
  const realFetch = window.fetch;
  const sizes = [];
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  window.fetch = async function(input, init) {
    const url = new URL(input instanceof Request ? input.url : input, location.href);
    const history = /^\/api\/sessions\/[^/]+\/history$/.test(url.pathname);
    if (history && url.searchParams.has('before')) await gate;
    const response = await realFetch.call(this, input, init);
    if (history) {
      sizes.push([url.search, (await response.clone().json()).items?.length]);
    }
    return response;
  };
  const frame = () => new Promise(requestAnimationFrame);
  const wait = async (condition) => {
    const end = performance.now() + 5000;
    while (!condition()) {
      if (performance.now() > end) throw new Error('browser condition not reached');
      await frame();
    }
  };
  [...document.querySelectorAll('aside .row .main')]
    .find(row => row.querySelector('.name').textContent.trim() === 'a huge chat')
    .click();
  const view = () => document.querySelector('.scroller');
  await wait(
    () => view()?.scrollTop > 500 && view().querySelector('.thread:not(.waiting)')
  );
  await frame();
  await frame();
  const read = () => {
    const box = view().getBoundingClientRect();
    const rows = [...view().querySelectorAll('.rows > [data-key]')].map(element => {
      const row = element.getBoundingClientRect();
      return {id: element.dataset.key, top: row.top-box.top, bottom:row.bottom-box.top};
    });
    return {
      unique: new Set(rows.map(row => row.id)).size === rows.length,
      visible: rows.filter(row => row.bottom > 0 && row.top < box.height),
    };
  };
  view().scrollTop = 160;
  view().dispatchEvent(new Event('scroll'));
  await frame();
  await frame();
  const before = read();
  release();
  await wait(() => sizes.some(([query])=>query.includes('before=')));
  await wait(() => !view().querySelector('.quiet'));
  for (let count = 0; count < 10; count++) await frame();
  const after=read();
  return {before,after,sizes};
})()
"""


async def check(ui: Review) -> None:
    """Run on the seeded huge chat at desktop size to expose height corrections."""
    await ui.size(1280, 800)
    await ui.fresh("canvas")
    result = await ui.js(PAGE_BACK)
    before = result["before"]
    after = result["after"]
    assert any("before=" in query and count > 0 for query, count in result["sizes"]), (
        result
    )
    assert before["unique"] and after["unique"], result
    before_ids = [row["id"] for row in before["visible"]]
    after_ids = [row["id"] for row in after["visible"]]
    assert before_ids == ["97"], result
    assert after_ids == before_ids, result
    assert abs(before["visible"][0]["top"] - after["visible"][0]["top"]) <= 1, result


SWITCH_CHATS = r"""
(async () => {
  const frame = () => new Promise(requestAnimationFrame);
  const wait = async (condition) => {
    const deadline = performance.now() + 6500;
    while (!condition()) {
      if (performance.now() > deadline) {
        throw new Error('browser condition not reached');
      }
      await frame();
    }
  };
  const view = () => [...document.querySelectorAll('.scroller')]
    .find(element => element.getBoundingClientRect().left === 0);
  const ready = () => view()?.querySelector('.thread:not(.waiting)');
  const read = () => {
    const scroller = view();
    const box = scroller.getBoundingClientRect();
    const rows = [...scroller.querySelectorAll('.rows > [data-key]')];
    const visible = rows.filter(element => {
      const row = element.getBoundingClientRect();
      return row.bottom > box.top && row.top < box.bottom;
    });
    return {
      ids: visible.map(element => element.dataset.key),
      top: visible[0]?.getBoundingClientRect().top - box.top,
      unique: new Set(rows.map(element => element.dataset.key)).size === rows.length,
    };
  };
  const open = async (name) => {
    const button = () => [...document.querySelectorAll('button.tile,button.row')]
      .find(element => element.innerText.includes(name));
    await wait(button);
    button().click();
    await wait(ready);
  };
  const back = async () => {
    document.querySelector('button[aria-label="back to sessions"]').click();
    await wait(() => !view());
  };

  await open('a huge chat');
  await wait(() => view().scrollTop > 500);
  const scroller = view();
  scroller.scrollTop = 160;
  scroller.dispatchEvent(new Event('scroll'));
  await wait(() => !scroller.querySelector('.quiet'));
  for (let count = 0; count < 12; count++) await frame();
  const initial = read();

  await back();
  await open('hello chat');
  await wait(() => read().ids.length > 0);
  const other = read();
  await back();
  await open('a huge chat');
  for (let count = 0; count < 12; count++) await frame();
  return { initial, other, restored: read() };
})()
"""


async def check_phone_switch(ui: Review) -> None:
    """Switch away from a paged-in reply and return to the same visible rows."""
    await ui.size(390, 844)
    await ui.fresh(None)
    result = await ui.js(SWITCH_CHATS)
    initial = result["initial"]
    other = result["other"]
    restored = result["restored"]
    assert initial["unique"] and other["unique"] and restored["unique"], result
    assert initial["ids"][0] == "97", result
    assert other["ids"][:2] == ["1", "2"], result
    assert restored["ids"] == initial["ids"], result
    assert abs(restored["top"] - initial["top"]) <= 1, result


SCROLLER = (
    "[...document.querySelectorAll('.scroller')]"
    ".sort((a, b) => b.clientHeight - a.clientHeight)[0]"
)

# Whenever the chat moves its scroll, consecutive rows must sit one gap apart.
TORN = (
    f"() => {{ const view = {SCROLLER};"
    r"""
  const gap = parseFloat(getComputedStyle(view.querySelector('.rows')).rowGap) || 0;
  window.__torn = [];
  const own = Object.getOwnPropertyDescriptor(Element.prototype, 'scrollTop');
  Object.defineProperty(Element.prototype, 'scrollTop', {
    configurable: true,
    get() { return own.get.call(this); },
    set(value) {
      if (this === view) {
        const rows = [...view.querySelectorAll('.rows > [data-index]')];
        for (let i = 1; i < rows.length; i++) {
          const [a, b] = [rows[i - 1], rows[i]];
          if (+b.dataset.index !== +a.dataset.index + 1) continue;
          const room = b.offsetTop - a.offsetTop - a.offsetHeight - gap;
          if (Math.abs(room) > 100) {
            window.__torn.push([+b.dataset.index, Math.round(room)]);
            break;
          }
        }
      }
      own.set.call(this, value);
    },
  });
}
"""
)


async def check_history_arriving(ui: Review, *, rounds: int = 3) -> None:
    """Scroll up a long chat while replies keep arriving. A reply makes Svelte
    add and drop rows a flush before it updates the rows it keeps, and the chat
    once read its place from that layout and sent the reader to the end."""
    await ui.size(1500, 830)
    await ui.fresh("canvas")
    await ui.js(
        """() => [...document.querySelectorAll('aside .row')]
          .find((row) => row.textContent.includes('a brisk chat'))
          .querySelector('button[aria-label="open full screen"]').click()"""
    )
    await ui.wait_js(
        f"""() => {{
          const view = {SCROLLER};
          return (
            !!view
            && view.scrollTop > 0
            && !!view.querySelector('.thread:not(.waiting)')
            && !!document.querySelector('.board-view .window-slot[data-type=session]')
          );
        }}""",
        limit=15.0,
        label="brisk chat ready",
    )
    await ui.frames(2)
    session = (await ui.windows())[0]["id"].removeprefix("session:")
    for _ in range(8):
        if not await ui.js(f"() => !!{SCROLLER}.querySelector('.quiet')"):
            break
        before_height = await ui.js(f"() => {SCROLLER}.scrollHeight")
        await ui.js(
            f"() => {{ const view = {SCROLLER}; view.scrollTop = 0;"
            " view.dispatchEvent(new Event('scroll')); }"
        )
        await ui.wait_js(
            f"(before) => {{ const view = {SCROLLER};"
            " return !view.querySelector('.quiet') || view.scrollHeight > before; }",
            before_height,
            limit=10.0,
            label="older transcript page",
        )
        await ui.frames(2)
    await ui.js(TORN)
    daemon = Daemon(ui.home, ui.env)
    daemon.connect()
    results = []
    for _ in range(rounds):
        await ui.js(
            f"() => {{ const view = {SCROLLER}; view.scrollTop = view.scrollHeight;"
            " view.dispatchEvent(new Event('scroll')); }"
        )
        await ui.wait_js(
            f"() => {{ const view = {SCROLLER};"
            " return view.scrollHeight - view.scrollTop - view.clientHeight <= 2; }",
            limit=10.0,
            label="scroll to transcript end",
        )
        await ui.frames(6)
        await ui.js("() => { window.__torn = []; }")
        done = asyncio.Event()
        replying = asyncio.create_task(reply(daemon, session, done))
        for _ in range(30):
            await ui.wheel(750, 415, 0, -120, wait=0.08)
        done.set()
        await replying
        await ui.wait_js(
            "() => !document.querySelector('button[aria-label=\"stop this turn\"]')",
            limit=10.0,
            label="arriving reply turn idle",
        )
        await ui.frames(6)
        results.append(await ui.js("() => window.__torn"))
    assert not any(results), results


async def reply(daemon: Daemon, session: str, done: asyncio.Event) -> None:
    """Sends short messages until done, each once the last one's turn has ended."""
    while not done.is_set():
        await asyncio.to_thread(daemon.say, session, "brief again")
