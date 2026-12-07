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

from pathlib import Path
from typing import Any

import kit


async def check(ui: kit.Review) -> None:
    """Save and refuse conflicting edits without dropping browser-owned drafts."""
    assert ui.env["ALBEDO_HOME"] == str(ui.home)
    assert ui.home.resolve() != (Path.home() / ".albedo").resolve()
    await ui.media(reduced_motion=True)

    async def frame() -> None:
        await ui.js(
            "() => new Promise(done => "
            "requestAnimationFrame(() => requestAnimationFrame(done)))"
        )

    async def node(role: str, name: str) -> Any:
        await frame()
        if name == "extensions" and await ui.js(
            "!!document.querySelector('.settings nav .draft')"
        ):
            name = "extensions unsaved changes"
        return await ui.page.wait_for(role=role, name=name, exact=True)

    async def click(name: str) -> None:
        await ui.page.click(await node("button", name))

    async def fill(name: str, text: str) -> None:
        await ui.page.fill(
            await node(
                "searchbox" if name == "filter extension settings" else "textbox", name
            ),
            text,
        )

    async def read(group: str) -> Any:
        return await ui.js(
            """async (group) => {
              const r = await fetch('/api/settings/' + group);
              if (!r.ok) throw new Error(await r.text());
              return await r.json();
            }""",
            group,
        )

    async def patch(group: str, value: dict[str, Any]) -> None:
        result = await ui.js(
            """async (group, value) => {
              const url = '/api/settings/' + group;
              const r = await fetch(url);
              const saved = await fetch(url, {
                method: 'PATCH',
                headers: {
                  'content-type': 'application/merge-patch+json',
                  'if-match': r.headers.get('etag'),
                },
                body: JSON.stringify(value),
              });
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
    await patch(
        "extensions", {"defaults": {"honcho": True, "discord": True, "mcp": True}}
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
    await ui.js(
        "document.querySelector("
        "'.settings input[aria-label=\"compact title bars\"]'"
        ").closest('details').open = true"
    )
    checkbox = await node("switch", "compact title bars")
    was = checkbox["checked"]
    # The switch paints its own knob; click its measured center as a pointer does.
    point = await ui.js("""() => {
      const input = document.querySelector('input[aria-label="compact title bars"]');
      input.scrollIntoView({block: 'nearest'});
      const r = input.getBoundingClientRect();
      return [r.x + r.width / 2, r.y + r.height / 2];
    }""")
    await ui.click(*point)
    await click("Close window")
    await ui.page.goto(ui.url)
    await click("Settings")
    await node("region", "Settings")
    await click("layout")
    await ui.js(
        "document.querySelector("
        "'.settings input[aria-label=\"compact title bars\"]'"
        ").closest('details').open = true"
    )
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
    await click("extensions")
    await click("all settings")
    await fill("filter extension settings", "subagents")
    await node("textbox", "open children")
    await fill("open children", "14")
    await click("New board")
    await frame()
    await click("Settings")
    assert (await node("textbox", "open children"))["value"] == "14"
    assert (
        await ui.js(
            "document.querySelectorAll('.window-slot[data-type=settings]').length"
        )
        == 1
    )
    print("PASS reopening settings returns to its board and preserves the draft")
    await click("extensions")
    await click("Honcho")
    await node("button", "sign in")
    await node("textbox", "workspace")
    await click("extensions")
    await click("Discord")
    await fill("message debounce (ms)", "650")
    await click("extensions")
    await click("MCP servers")
    await node("textbox", "retry")
    await click("extensions")
    await click("Discord")
    assert (await node("textbox", "message debounce (ms)"))["value"] == "650"
    await click("extensions")
    await click("all settings")
    assert (await node("textbox", "open children"))["value"] == "14"
    await click("Close window")
    await node("button", "discard changes and close")
    await click("keep editing")
    await click("save")
    await saved()
    group = await read("extension_settings")
    discord = next(s for s in group["sections"] if s["name"] == "discord")
    assert (
        next(f for f in discord["fields"] if f["key"] == "debounceMs")["value"] == 650
    )
    subagents = next(s for s in group["sections"] if s["name"] == "subagents")
    assert (
        next(f for f in subagents["fields"] if f["key"] == "maxOpenChildren")["value"]
        == 14
    )
    print("PASS section switches preserve drafts and saves reach the daemon")

    await fill("open children", "15")
    await patch("extension_settings", {"values": {"subagents": {"maxDepth": 4}}})
    await click("save")
    await node("button", "discard my edits and reload")
    assert (await node("textbox", "open children"))["value"] == "15"
    assert (await node("button", "save"))["disabled"]
    await click("discard my edits and reload")
    await ui.page.wait_for(role="textbox", name="open children", value="14")
    assert (await node("textbox", "nesting depth"))["value"] == "4"
    print("PASS stale saves retain edits and never overwrite another client's change")

    await fill("open children", "0")
    await click("save")
    await node("alert", "")
    assert (await node("textbox", "open children"))["value"] == "0"
    await fill("open children", "9" * 100)
    assert (await node("button", "save"))["disabled"]
    await fill("open children", "")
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
        "PASS invalid values cannot save; "
        "reset restores inheritance only for that field"
    )

    await fill("open children", "16")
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
    await ui.page.select(
        await node("combobox", "settings section"), "extension-directory"
    )
    await click("Honcho")
    await node("textbox", "workspace")
    await node("button", "sign in")
    await click("Close settings")
    await frame()
    assert not await ui.js("!!document.querySelector('dialog[open]')")
    print("PASS phones retain the full-screen settings view")
    assert not await ui.errors(), await ui.errors()
