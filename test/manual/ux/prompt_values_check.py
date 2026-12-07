"""Exercise prompt adapter state that the API-only tests cannot observe.

Run ``await check(ui)`` with a fresh seeded Review from kit.py.
"""

import json
from typing import Any

from kit import Review, tools


async def check(ui: Review) -> dict[str, Any]:
    async def api(
        path: str,
        body: Any = None,
        *,
        method: str = "GET",
        headers: dict[str, str] | None = None,
    ) -> Any:
        media = (
            "application/merge-patch+json" if method == "PATCH" else "application/json"
        )
        options = {
            "method": method,
            "headers": {"content-type": media, **(headers or {})},
        }
        if body is not None:
            options["body"] = json.dumps(body)
        result = await ui.page.evaluate(
            f"""async () => {{
                const r = await fetch(
                    {json.dumps("/api" + path)}, {json.dumps(options)}
                );
                return {{status: r.status, value: await r.json()}};
            }}"""
        )
        assert 200 <= result["status"] < 300, result
        return result["value"]

    async def click(name: str) -> None:
        snapshot = await ui.page.observe()
        await ui.page.click(tools.browser.one(snapshot, role="button", name=name))

    async def select(name: str, value: str) -> None:
        snapshot = await ui.page.observe()
        await ui.page.select(
            tools.browser.one(snapshot, role="combobox", name=name), value
        )

    async def ready(name: str) -> bool:
        await ui.page.wait_for(role="button", name=name)
        return await ui.page.evaluate(
            f"""() => new Promise(resolve => {{
                const name = {json.dumps(name)};
                const done = value => {{
                    clearTimeout(timer);
                    observer.disconnect();
                    resolve(value);
                }};
                const check = () => {{
                    const button = [...document.querySelectorAll('button')].find(
                        b => b.textContent.trim() === name
                    );
                    if (button && !button.disabled) done(true);
                }};
                const observer = new MutationObserver(check);
                const timer = setTimeout(() => done(false), 5000);
                observer.observe(
                    document.body,
                    {{subtree: true, childList: true, attributes: true}}
                );
                check();
            }})"""
        )

    async def open_switcher() -> None:
        await click("Settings")
        snapshot = await ui.page.observe()
        focus = tools.browser.find(snapshot, role="button", name="Focus window")
        await ui.page.click(focus[-1])
        await click("personas")
        await select("switch persona in session", session_id)
        await ui.page.wait_for(role="combobox", name="Persona")

    await ui.size(1440, 900)
    await ui.load("sections")
    page = await api("/sessions?limit=200")
    session_id = next(
        item["id"] for item in page["items"] if item["name"] == "hello chat"
    )
    path = "/extensions/personas/items/prompt-refresh-check"
    await api(
        path,
        {
            "workspace": "",
            "name": "Original Guide",
            "description": "",
            "body": "Keep the main instructions.",
            "includes": [],
            "model": None,
            "effort": None,
            "compaction": None,
        },
        method="PUT",
        headers={"if-none-match": "*"},
    )
    await open_switcher()
    await select("Persona", "prompt-refresh-check")
    await ui.page.wait_for(role="status", text="Loading persona", state="absent")
    await click("Original Guide")
    await ui.page.wait_for(role="button", name="Edit")
    await click("Edit")
    await ui.page.wait_for(role="textbox", name="Name")
    snapshot = await ui.page.observe()
    await ui.page.fill(
        tools.browser.one(snapshot, role="textbox", name="Name"), "Updated Guide"
    )
    await click("Save revision")
    await ui.page.wait_for(role="button", name="Edit")
    assert await ready("Switch persona"), "catalog refresh left the adapter pending"
    await click("Switch persona")
    await ui.page.wait_for(role="button", name="Refresh pinned persona")
    current = await api(f"/sessions/{session_id}")
    head = await api(path + "?workspace=")
    failures = []
    source = current["prompts"]["sources"][0]
    if (
        source["revision"] != head["revision"]
        or current["assistant_name"] != head["name"]
    ):
        failures.append("catalog refresh applied a stale resolved revision")
    revision_check = {"bound": source["revision"], "head": head["revision"]}
    screenshots = [str(await ui.shot("catalog-refresh-bound-head"))]

    await api(
        f"/sessions/{session_id}/configuration",
        {"prompts": None, "assistant_name": "Only Name"},
        method="PATCH",
        headers={"if-match": current["configuration_etag"]},
    )
    url = await ui.page.evaluate("location.href")
    await ui.page.goto(url)
    await ui.page.wait_for(role="button", name="Settings")
    await open_switcher()
    clear_enabled = await ready("Switch persona")
    if not clear_enabled:
        failures.append("identity-only configuration cannot be cleared")
    else:
        screenshots.append(str(await ui.shot("identity-only-clear-ready")))
        await click("Switch persona")
        await ui.page.wait_for(role="button", name="Switch persona")
        cleared = await api(f"/sessions/{session_id}")
        assert cleared["prompts"] is None and cleared["assistant_name"] is None, cleared
        for key in ("provider_profile", "model", "effort"):
            assert cleared[key] == current[key], (key, current[key], cleared[key])
    result = {
        "revision": revision_check,
        "identity_clear_enabled": clear_enabled,
        "failures": failures,
        "screenshots": screenshots,
    }
    assert not failures, json.dumps(result)
    return result
