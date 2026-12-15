"""Check phone navigation, composer taps and the full-screen chat palette.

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


async def _tap(ui: kit.Review, selector: str) -> None:
    point = await ui.js(
        """selector => {
          const r = document.querySelector(selector)?.getBoundingClientRect();
          return r?.width && {x: r.x + r.width / 2, y: r.y + r.height / 2};
        }""",
        selector,
    )
    assert point, f"{selector} is not visible"
    for kind, points in (("touchStart", [point]), ("touchEnd", [])):
        await ui.page.cdp.send(
            "Input.dispatchTouchEvent", {"type": kind, "touchPoints": points}
        )


async def _check_context(ui: kit.Review) -> None:
    picker = ".composer.compact .context-picker"
    window = f"{picker} input"
    strategy = f"{picker} [aria-haspopup=menu]"
    visible = "s => !!document.querySelector(s)?.offsetWidth"
    await _wait(ui, visible, f"{picker} .context-chip")
    await _tap(ui, f"{picker} .context-chip")
    await _tap(ui, window)
    await ui.type("128k")
    # Blurring the field starts a save before the strategy button gets its click.
    await _tap(ui, strategy)
    await _wait(
        ui,
        "s => !!document.querySelector(s)",
        f"{strategy}[aria-expanded=true], .composer.compact.resting",
    )
    assert await ui.js(visible, strategy), "window save hid the strategy menu"
    option = f"{picker} [role=menuitemradio][aria-checked=false]:enabled"
    await _wait(ui, visible, option)
    choice = await ui.js("s => document.querySelector(s).innerText.trim()", option)
    await _tap(ui, option)
    await _wait(ui, visible, f"{window}:enabled")
    configuration = """async () => {
      const path = `/api/sessions/${history.state.session}/configuration`;
      return (await fetch(path)).json();
    }"""
    saved = await ui.js(configuration)
    assert saved["context_window"] == 128_000
    assert saved["selection"]["extensions"].get(choice) is True
    await _tap(ui, f"{picker} .reset-x")
    await _wait(ui, visible, f"{window}:enabled")
    assert (await ui.js(configuration))["context_window"] is None


async def _check_preview(ui: kit.Review) -> None:
    await ui.js("""async () => {
      const canvas = document.createElement('canvas');
      const image = await new Promise(done => canvas.toBlob(done));
      const files = new DataTransfer();
      files.items.add(new File([image], 'sample.png', {type:'image/png'}));
      const input = document.querySelector('.composer.compact input[type=file]');
      input.files = files.files;
      input.dispatchEvent(new Event('change', {bubbles:true}));
    }""")
    tile = ".composer.compact .inline-tile"
    await _wait(ui, "s => !!document.querySelector(s)?.offsetWidth", tile)
    await _tap(ui, tile)
    remove = ".composer.compact .loupe-drop"
    await _wait(ui, "s => !!document.querySelector(s)?.offsetWidth", remove)
    await _tap(ui, remove)
    assert await ui.js("s => !document.querySelector(s)", tile)
    assert await ui.js(
        "() => document.querySelector('.composer.compact .editor').textContent === ''"
    )


async def _check_overflow(ui: kit.Review) -> None:
    editor = ".composer.compact .editor"
    await _tap(ui, editor)
    await ui.type("keep this draft")
    await ui.size(256, 844)
    more = ".composer.compact .more-button"
    await _wait(ui, "s => !!document.querySelector(s)?.offsetWidth", more)
    await _tap(ui, more)
    await _wait(ui, "s => !!document.querySelector(s)", f"{more}[aria-expanded=true]")
    draft = await ui.js("s => document.querySelector(s).innerText.trim()", editor)
    assert draft == "keep this draft", "opening Chat tools submitted the draft"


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

    # A mouse click moves focus before pointerup. A tap can move it afterwards.
    await ui.page.cdp.send("Emulation.setTouchEmulationEnabled", {"enabled": True})
    try:
        model = ".composer.compact .model-chip"
        sheet = "dialog.model-sheet[open]"
        await _tap(ui, ".composer.compact .editor")
        await _wait(ui, "s => !!document.querySelector(s)?.offsetWidth", model)
        await _tap(ui, model)
        await _wait(
            ui,
            "s => !!document.querySelector(s)",
            f"{sheet}, .composer.compact.resting",
        )
        assert await ui.js("s => !!document.querySelector(s)", sheet), (
            "the empty composer collapsed instead of opening the model picker"
        )
        await _tap(ui, f"{sheet} header button")
        await _check_context(ui)
        await _tap(ui, ".composer.compact .context-chip")
        await _check_preview(ui)
        await _check_overflow(ui)
    finally:
        await ui.page.cdp.send("Emulation.setTouchEmulationEnabled", {"enabled": False})
