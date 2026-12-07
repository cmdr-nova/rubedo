"""Check phone drawer re-selection and palette navigation in full-screen chat.

Run with a disposable UI review from README.md::

    import session_navigation_check
    await session_navigation_check.check(ui)

The daemon suite cannot observe which chat the browser puts in front.
"""

import asyncio

import kit

FIRST = ("hello chat", "hi there")
SECOND = ("markdown, code and tables", "think about where this goes")


async def _wait(ui: kit.Review, condition: str, *args: str) -> None:
    async with asyncio.timeout(10):
        while not await ui.js(condition, *args):  # noqa: ASYNC110  # polling browser DOM
            await asyncio.sleep(0.05)


async def check(ui: kit.Review) -> None:
    await ui.size(1440, 900)
    await ui.fresh()
    await _wait(
        ui,
        """name => {
          const row = [...document.querySelectorAll('aside .row')].find(
            item => item.querySelector('.name')?.textContent.trim() === name);
          const button = row?.querySelector('[aria-label="open full screen"]');
          button?.click();
          return !!button;
        }""",
        FIRST[0],
    )
    for index, (name, text) in enumerate((FIRST, SECOND, FIRST)):
        if index:
            await ui.palette(name)
        await _wait(
            ui,
            """(name, text) => {
              const focus = document.querySelector('.focus');
              return focus?.getAttribute('aria-label') === name &&
                focus.querySelector('.thread')?.innerText.includes(text);
            }""",
            name,
            text,
        )

    await ui.size(390, 844)
    pick = """name => {
      const button = [...document.querySelectorAll('.sessions button')].find(
        item => item.querySelector('.name')?.textContent.trim() === name);
      button?.click();
      return !!button;
    }"""
    for index, (name, text) in enumerate((FIRST, SECOND, FIRST, FIRST)):
        if index:
            await _wait(
                ui,
                """() => {
                  const handle = document.querySelector('.chat button.handle');
                  handle?.click();
                  return !!handle;
                }""",
            )
        before = await ui.js("() => [history.length, history.state?.session]")
        await _wait(ui, pick, name)
        await _wait(
            ui,
            """text => !document.querySelector('.drawer') &&
              document.querySelector('.thread')?.innerText.includes(text)""",
            text,
        )
        after = await ui.js("() => [history.length, history.state?.session]")
        if index == 3:
            assert after == before, (
                "re-selecting the current chat added a history entry"
            )
        else:
            assert after[0] == before[0] + 1 and after[1] != before[1]
