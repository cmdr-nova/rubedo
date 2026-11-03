"""Opt-in global Extensions UI checks against a disposable kit daemon.

Run after settings_check has installed its no-credential settings-test profile.
The HTTP suite cannot catch accidental session controls or dependency-thread structure.
"""

from __future__ import annotations

from pathlib import Path

import kit


async def check(ui: kit.Review) -> None:
    """Edit global defaults without selecting, creating or reloading a session."""
    assert ui.home.resolve() != (Path.home() / ".albedo").resolve()
    await ui.size(1440, 1000)
    await ui.page.goto(ui.url)

    async def node(role: str, name: str):
        await ui.js(
            "() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))"
        )
        return await ui.page.wait_for(role=role, name=name, exact=True)

    async def click(name: str) -> None:
        await ui.page.click(await node("button", name))

    async def api(method: str, path: str, body=None):
        return await ui.js(
            """async (method, path, body) => {
          const headers = {accept:'application/json'};
          if (body !== null) headers['content-type'] = 'application/merge-patch+json';
          if (method === 'PATCH') headers['if-match'] = (await fetch('/api'+path)).headers.get('etag');
          const response = await fetch('/api'+path,{method,headers,...(body === null ? {} : {body:JSON.stringify(body)})});
          if (!response.ok) throw new Error(await response.text());
          return response.json();
        }""",
            method,
            path,
            body,
        )

    before = await api("GET", "/sessions?scope=roots&limit=200")
    original = await api("GET", "/settings?group=extensions")
    await ui.key(",", kit.CTRL)
    await click("extensions")
    await node("button", "Disable skills globally")
    assert not await ui.js(
        "!!document.querySelector('[aria-label=\"Extension selection\"] select')"
    )
    assert not await ui.js(
        "!!document.querySelector('[aria-label=\"Extension selection\"] details')"
    )
    assert await api("GET", "/sessions?scope=roots&limit=200") == before
    assert await ui.js("""() => {
      const rows = [...document.querySelectorAll('.threads article')];
      const ids = rows.map(row => row.getAttribute('aria-label'));
      const skills = rows.find(row => row.getAttribute('aria-label') === 'Extension skills');
      const parent = skills.closest('li').parentElement.closest('li')?.querySelector(':scope > article');
      return new Set(ids).size === ids.length && parent?.getAttribute('aria-label') === 'Extension python';
    }""")
    print(
        "PASS global inventory loads once per extension with dependency thread ancestry, without sessions"
    )
    view = await ui.js(
        "document.querySelector('.svelte-flow__viewport').style.transform"
    )
    wheel = await ui.js("""() => {
      const content = document.querySelector('.settings .content');
      content.scrollTop = 0;
      const r = content.getBoundingClientRect();
      return [r.x + r.width / 2, r.y + r.height / 2];
    }""")
    await ui.wheel(wheel[0], wheel[1], 0, -180)
    await ui.js("document.querySelector('.settings .content').scrollTop = 100")
    await ui.wheel(wheel[0], wheel[1], 2, 180)
    await node("button", "Disable skills globally")
    assert await ui.js("document.querySelector('.settings .content').scrollTop") > 100
    await ui.js(
        "const c = document.querySelector('.settings .content'); c.scrollTop = c.scrollHeight"
    )
    await ui.wheel(wheel[0], wheel[1], 0, 180)
    assert (
        await ui.js("document.querySelector('.svelte-flow__viewport').style.transform")
        == view
    )
    await ui.wheel(wheel[0], wheel[1], 0, -100, mods=kit.CTRL)
    assert (
        await ui.js("document.querySelector('.svelte-flow__viewport').style.transform")
        != view
    )
    await ui.js("document.activeElement.blur()")
    await ui.key("0", kit.SHIFT)
    print(
        "PASS settings scrolls without panning the canvas, including at edges; pinch still zooms"
    )

    await ui.page.fill(await node("searchbox", "Filter extensions"), "skills")
    try:
        await click("Disable skills globally")
        await node("button", "Enable skills globally")
        assert not await ui.js(
            "[...document.querySelectorAll('button')].some(b => b.textContent.includes('Confirm'))"
        )
        assert (await api("GET", "/settings?group=extensions"))["defaults"][
            "skills"
        ] is False
        assert await api("GET", "/sessions?scope=roots&limit=200") == before
        print("PASS toggles change only global defaults")

        await api("PATCH", "/settings?group=extensions", {"defaults": {"skills": True}})
        await click("Enable skills globally")
        await node("button", "Disable skills globally")
        assert await ui.js(
            "[...document.querySelectorAll('[role=alert]')].some(el => el.textContent.includes('choices changed elsewhere'))"
        )
        assert (await api("GET", "/settings?group=extensions"))["defaults"][
            "skills"
        ] is True
        print("PASS stale writes refresh rather than overwrite global choices")

        await ui.page.fill(await node("searchbox", "Filter extensions"), "python")
        await click("Disable python globally")
        await node("alert", "")
        assert await ui.js(
            "[...document.querySelectorAll('[role=alert]')].some(el => /requir|depend/i.test(el.textContent))"
        )
        assert (
            "python" not in (await api("GET", "/settings?group=extensions"))["defaults"]
        )
        print("PASS dependency refusal leaves the global selection unchanged")
        assert not await ui.errors(), await ui.errors()
    finally:
        await api(
            "PATCH",
            "/settings?group=extensions",
            {"defaults": {"skills": original["defaults"].get("skills")}},
        )
