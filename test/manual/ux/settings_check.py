"""Settings through the real web client and private daemon (opt-in browser check).

The HTTP E2E suite cannot exercise browser drafts, canvas window identity or
focus. Run on a disposable kit review, never a person's daemon: this changes
its settings. From an albedo kernel after building the client::

    import sys; sys.path.insert(0, "test/manual/ux")
    import kit, settings_check
    ui = await kit.start("settings", dist=...)
    try:
        await settings_check.check(ui)
    finally:
        print(await ui.stop())
"""

from __future__ import annotations

from pathlib import Path

import kit


async def check(ui: kit.Review) -> None:
    """Save and refuse conflicting edits without dropping browser-owned drafts."""
    assert ui.env["ALBEDO_HOME"] == str(ui.home)
    assert ui.home.resolve() != (Path.home() / ".albedo").resolve()
    await ui.media(reduced_motion=True)

    async def frame() -> None:
        await ui.js(
            "() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))"
        )

    async def node(role: str, name: str):
        await frame()
        return await ui.page.wait_for(
            role=role,
            name=name,
            exact=name not in {"extension settings"},
        )

    async def click(name: str) -> None:
        await ui.page.click(await node("button", name))

    async def fill(name: str, text: str) -> None:
        await ui.page.fill(
            await node(
                "searchbox" if name == "filter extension settings" else "textbox", name
            ),
            text,
        )

    async def read(group: str):
        return await ui.js(
            """async (group) => {
              const r = await fetch('/api/settings/' + group);
              if (!r.ok) throw new Error(await r.text());
              return await r.json();
            }""",
            group,
        )

    async def patch(group: str, value: dict) -> None:
        result = await ui.js(
            """async (group, value) => {
              const url = '/api/settings/' + group;
              const r = await fetch(url);
              const saved = await fetch(url, {method:'PATCH',
                headers:{'content-type':'application/merge-patch+json', 'if-match':r.headers.get('etag')},
                body:JSON.stringify(value)});
              return {status:saved.status, body:await saved.json()};
            }""",
            group,
            value,
        )
        assert result["status"] == 200, result

    async def saved() -> None:
        await ui.page.wait_for(role="status", name="Settings saved")

    # Add no-credential profiles pointing at a closed local port; no live provider.
    await patch(
        "providers",
        {
            "default_profile": "settings-test",
            "profiles": {
                name: {
                    "extension": "openai",
                    "endpoint": "http://127.0.0.1:1/v1",
                    "protocol": "chat_completions",
                    "model": "test-model",
                }
                for name in ("settings-test", "settings-other")
            },
        },
    )
    await patch(
        "extension_settings",
        {"values": {"subagents": {"maxOpenChildren": None, "maxDepth": 3}}},
    )
    # Start closed, then use the same shortcut a person uses.
    if await ui.js("!!document.querySelector('.window-slot[data-type=settings]')"):
        await click("Close window")
        if await ui.js("!!document.querySelector('.confirmation')"):
            await click("discard changes and close")
    await ui.key(",", kit.CTRL)
    await node("region", "Settings")
    await click("Settings")
    await ui.key(",", kit.CTRL)
    await frame()
    assert (
        await ui.js(
            "document.querySelectorAll('.window-slot[data-type=settings]').length"
        )
        == 1
    )
    assert not await ui.js("!!document.querySelector('dialog[open]')")
    assert await ui.js(
        "!!document.activeElement.closest('.window-slot[data-type=settings]')"
    )
    print("PASS config button and shortcut reuse and focus one canvas window")
    before = await ui.js("localStorage.getItem('albedo.boards.v1')")
    await ui.key("b")
    assert await ui.js("localStorage.getItem('albedo.boards.v1')") == before
    await ui.key("Tab")
    assert await ui.js(
        "!!document.activeElement.closest('.window-slot[data-type=settings]')"
    )
    print("PASS settings controls do not trigger board shortcuts")

    await click("layout")
    checkbox = await node("switch", "compact title bars")
    was = checkbox["checked"]
    # The switch paints its own knob; click its measured center as a pointer does.
    point = await ui.js("""() => {
      const r = document.querySelector('input[aria-label="compact title bars"]').getBoundingClientRect();
      return [r.x + r.width / 2, r.y + r.height / 2];
    }""")
    await ui.click(*point)
    await click("Close window")
    await ui.page.goto(ui.url)
    await click("Settings")
    await node("region", "Settings")
    await click("layout")
    assert (await node("switch", "compact title bars"))["checked"] != was
    print("PASS browser preferences survive reload")

    await click("providers")
    await ui.page.select(
        await node("combobox", "new sessions start on"), "settings-other"
    )
    await ui.page.wait_for(
        role="combobox",
        name="new sessions start on",
        value="OpenAI-compatible · settings-other",
    )
    assert (await read("providers"))["default_profile"] == "settings-other"
    print(
        "PASS the providers page saves where new sessions start as soon as it changes"
    )
    await click("extension settings")
    await node("navigation", "Extension config categories")
    assert await ui.js("""() => {
      const nav = document.querySelector('[aria-label="Extension config categories"]');
      const names = [...nav.querySelectorAll('button')].map(b => b.textContent.trim());
      const headings = [...document.querySelectorAll('[data-category]')].map(h => h.textContent.trim());
      return JSON.stringify(names) === JSON.stringify(headings);
    }""")
    await click("agents")
    await frame()
    assert (
        await ui.js(
            "document.querySelector('.categories [aria-current]')?.textContent.trim()"
        )
        == "agents"
    )
    wheel = await ui.js("""() => {
      const root = document.querySelector('.settings .content');
      const r = root.getBoundingClientRect();
      const heading = document.querySelector('[data-category=context]').getBoundingClientRect();
      return [r.x + 50, r.y + 100, 0, heading.top - r.top - 16];
    }""")
    await ui.wheel(*wheel)
    await frame()
    assert (
        await ui.js(
            "document.querySelector('.categories [aria-current]')?.textContent.trim()"
        )
        == "context"
    )
    print(
        "PASS category outline follows page order, jumps, and tracks manual scrolling"
    )
    await fill("filter extension settings", "Subagents")
    assert await ui.js("document.querySelectorAll('.categories button').length") == 1
    await node("textbox", "Open children")
    await fill("Open children", "14")
    await click("New board")
    await frame()
    await click("Settings")
    assert (await node("textbox", "Open children"))["value"] == "14"
    assert (
        await ui.js(
            "document.querySelectorAll('.window-slot[data-type=settings]').length"
        )
        == 1
    )
    print("PASS reopening settings returns to its board and preserves the draft")
    await click("tool sign-ins")
    await node("region", "Honcho")
    await click("extension settings")
    assert (await node("textbox", "Open children"))["value"] == "14"
    await click("Close window")
    await node("button", "discard changes and close")
    await click("keep editing")
    await click("save")
    await saved()
    group = await read("extension_settings")
    subagents = next(s for s in group["sections"] if s["name"] == "subagents")
    assert (
        next(f for f in subagents["fields"] if f["key"] == "maxOpenChildren")["value"]
        == 14
    )
    print("PASS section switches preserve drafts and saves reach the daemon")

    await fill("Open children", "15")
    await patch("extension_settings", {"values": {"subagents": {"maxDepth": 4}}})
    await click("save")
    await node("button", "discard my edits and reload")
    assert (await node("textbox", "Open children"))["value"] == "15"
    assert (await node("button", "save"))["disabled"]
    await click("discard my edits and reload")
    await ui.page.wait_for(role="textbox", name="Open children", value="14")
    assert (await node("textbox", "Nesting depth"))["value"] == "4"
    print("PASS stale saves retain edits and never overwrite another client's change")

    await fill("Open children", "0")
    await click("save")
    await node("alert", "")
    assert (await node("textbox", "Open children"))["value"] == "0"
    await fill("Open children", "9" * 100)
    assert (await node("button", "save"))["disabled"]
    await fill("Open children", "")
    await click("save")
    await saved()
    group = await read("extension_settings")
    subagents = next(s for s in group["sections"] if s["name"] == "subagents")
    assert (
        next(f for f in subagents["fields"] if f["key"] == "maxOpenChildren")["value"]
        is None
    )
    assert next(f for f in subagents["fields"] if f["key"] == "maxDepth")["value"] == 4
    print(
        "PASS invalid values cannot save; reset restores inheritance only for that field"
    )

    await fill("Open children", "16")
    await ui.js("document.activeElement.blur()")
    await ui.key("w")
    await node("button", "discard changes and close")
    await click("discard changes and close")
    await frame()
    assert not await ui.js(
        "!!document.querySelector('.window-slot[data-type=settings]')"
    )
    assert not await ui.js("!!document.querySelector('.window-parking .settings')")
    print("PASS window close shortcut protects drafts and releases the closed editor")

    await ui.size(390, 844)
    await click("settings")
    await node("dialog", "Settings")
    await ui.page.select(await node("combobox", "settings section"), "configuration")
    await click("agents")
    await frame()
    assert await ui.js("""() => {
      const dialog = document.querySelector('dialog');
      const active = dialog.querySelector('.categories [aria-current]');
      const heading = dialog.querySelector('[data-category=agents]').getBoundingClientRect();
      const outline = dialog.querySelector('.categories').getBoundingClientRect();
      return active?.textContent.trim() === 'agents' && heading.top >= outline.bottom;
    }""")
    await click("Close settings")
    await frame()
    assert not await ui.js("!!document.querySelector('dialog[open]')")
    print("PASS phones retain the full-screen settings view")
    assert not await ui.errors(), await ui.errors()
