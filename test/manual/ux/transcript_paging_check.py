"""Verify that a real older history page preserves the visible transcript rows."""

from __future__ import annotations

from kit import Review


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
    if (history) sizes.push([url.search, (await response.clone().json()).items?.length]);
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
  await wait(() => view()?.scrollTop > 500 && view().querySelector('.thread:not(.waiting)')); await frame(); await frame();
  const read = () => {
    const box = view().getBoundingClientRect();
    const rows = [...view().querySelectorAll('.rows > [data-key]')].map(element => {
      const row = element.getBoundingClientRect();
      return {id: element.dataset.key, top: row.top-box.top, bottom:row.bottom-box.top};
    });
    return {y:view().scrollTop, height:view().clientHeight,mounted:rows.length,unique:new Set(rows.map(row=>row.id)).size===rows.length,visible:rows.filter(row=>row.bottom>0&&row.top<box.height)};
  };
  view().scrollTop=160; view().dispatchEvent(new Event('scroll'));
  await frame(); await frame();
  const before = read();
  release();
  await wait(() => sizes.some(([query])=>query.includes('before=')));
  await wait(() => !view().querySelector('.quiet'));
  for(let count=0;count<10;count++) await frame();
  const after=read();
  return {before,after,sizes};
})()
"""


async def check(ui: Review) -> None:
    """Run on the seeded huge chat at desktop size to expose large height corrections."""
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
