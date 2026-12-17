"""Native iframe scrolling across standard and Retina-class display densities.

Run from an albedo kernel with the UI review kit (see README.md)::

    import artifact_touch_check
    await artifact_touch_check.check(ui)

Replaces the review board and preferences; use a disposable kit run.
Uses the fake provider's scrollable artifact, the real sandbox and native touch
contacts, not wheel events disguised as touch. A fixed 60% cutoff used to make
readable artifacts inert on dense screens while chats still scrolled.

Covers standard density and Retina-class densities (pixel ratios >= 2) on
both desktop and mobile viewports. Requires a real browser; daemon-only E2E
cannot exercise native iframe gestures.
"""

import asyncio
import json
from typing import Any

import kit

_DENSITY_CASES = (
    (900, 3, 0.5, True, False),
    (430, 3, 0.4, True, True),
    (900, 2, 0.45, True, True),
    (1440, 2, 0.45, True, False),
    (1440, 2, 0.4, False, False),
    (900, 3, 0.4, True, False),
    (900, 3, 0.39, False, False),
    (900, 4, 0.375, True, False),
    (900, 4, 0.36, False, False),
    (1200, 0.5, 0.6, True, False),
    (1200, 1, 0.55, False, False),
    (1200, 1, 0.6, True, False),
    (1200, 1, 0.8, True, False),
)


async def _wait_persisted_artifact(
    ui: kit.Review,
) -> tuple[dict[str, str], str, dict[str, Any]]:
    # Board saves are debounced; a visible title can precede its record.
    await ui.wait_js(
        """() => {
          const active = JSON.parse(
            localStorage.getItem('albedo.boards.v1') ?? '{}'
          ).active;
          const board = JSON.parse(
            localStorage.getItem('albedo.board.v3:' + String(active))
            ?? '{"windows":{}}'
          );
          return Object.values(board.windows ?? {}).some(
            (w) => w.type === 'artifact'
          );
        }""",
        limit=10.0,
        label="persisted artifact window",
    )
    saved = await ui.storage()
    active = json.loads(saved.get("albedo.boards.v1", "{}")).get("active")
    key = "albedo.board.v3:" + str(active)
    board = json.loads(saved.get(key, '{"windows":{}}'))
    return saved, key, board


async def _eval_in_world(cdp: Any, context_id: int, expression: str) -> Any:
    response = await cdp.send(
        "Runtime.evaluate",
        {
            "expression": expression,
            "contextId": context_id,
            "returnByValue": True,
        },
    )
    return response["result"]["value"]


async def _dispatch_touch_scroll(
    ui: kit.Review, box: dict[str, Any]
) -> tuple[float, float]:
    x, y = box["x"] + box["width"] / 2, box["bottom"] - 35
    await ui.page.cdp.send(
        "Input.dispatchTouchEvent",
        {"type": "touchStart", "touchPoints": [{"x": x, "y": y, "id": 0}]},
    )
    distance = min(200, box["height"] - 70)

    async def move_touch(tx: float, ty: float) -> None:
        await ui.page.cdp.send(
            "Input.dispatchTouchEvent",
            {"type": "touchMove", "touchPoints": [{"x": tx, "y": ty, "id": 0}]},
        )

    await ui.gestures.glide(
        (x, y),
        (x, y - distance),
        steps=15,
        step_interval=0.025,
        emit=move_touch,
    )
    await ui.page.cdp.send(
        "Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []}
    )
    await ui.gestures.dwell(0.3)
    return x, y


async def _check_wheel_behavior(
    ui: kit.Review,
    cdp: Any,
    context_id: int,
    x: float,
    y: float,
    after: float,
    *,
    enabled: bool,
) -> None:
    if enabled:
        await ui.page.cdp.send(
            "Input.synthesizeScrollGesture",
            {
                "x": x,
                "y": y - 30,
                "yDistance": -100,
                "gestureSourceType": "mouse",
            },
        )
        assert await _eval_in_world(cdp, context_id, "scrollY") > after, (
            "mouse scrolling regressed"
        )
        return
    viewport = "() => document.querySelector('.svelte-flow__viewport').style.transform"
    before_pan = await ui.js(viewport)
    await ui.page.cdp.send(
        "Input.dispatchMouseEvent",
        {
            "type": "mouseWheel",
            "x": x,
            "y": y - 10,
            "deltaX": 0,
            "deltaY": 100,
        },
    )
    await ui.js("() => new Promise(requestAnimationFrame)")
    assert await ui.js(viewport) != before_pan, "overview wheel did not pan the canvas"


async def _wait_pointer_state(ui: kit.Review, wanted: bool) -> None:
    await ui.wait_js(
        """(wanted) => {
          const iframe = document.querySelector('.window-slot .artifact iframe');
          if (!iframe) return false;
          return (getComputedStyle(iframe).pointerEvents !== 'none') === wanted;
        }""",
        wanted,
        limit=10.0,
        label=f"artifact iframe pointerEvents enabled={wanted}",
    )


async def _check_live_density_change(ui: kit.Review, width: int) -> None:
    # Changing displays must update the frame without reload. Include a
    # resize: CDP density-only overrides can defer resolution events.
    for ratio, wanted in ((1, False), (3, True)):
        await ui.page.cdp.send(
            "Emulation.setDeviceMetricsOverride",
            {
                "width": width + (ratio == 1),
                "height": 900,
                "deviceScaleFactor": ratio,
                "mobile": True,
            },
        )
        await asyncio.wait_for(_wait_pointer_state(ui, wanted), timeout=10)
    print("PASS live density change: 3x -> 1x -> 3x without reload")


async def _run_density_case(
    ui: kit.Review,
    saved: dict[str, str],
    key: str,
    board: dict[str, Any],
    prefs: dict[str, Any],
    artifact: dict[str, Any],
    width: int,
    density: float,
    zoom: float,
    *,
    enabled: bool,
    dark: bool,
) -> None:
    await ui.page.cdp.send(
        "Emulation.setDeviceMetricsOverride",
        {
            "width": width,
            "height": 900,
            "deviceScaleFactor": density,
            "mobile": width < 1000,
        },
    )
    await ui.page.cdp.send(
        "Emulation.setTouchEmulationEnabled",
        {"enabled": True, "maxTouchPoints": 5},
    )
    prefs["theme"] = "dark" if dark else "light"
    saved["albedo.prefs.v4"] = json.dumps(prefs)
    board["root"]["viewport"] = {"x": 30, "y": 70, "zoom": zoom}
    saved[key] = json.dumps(board)
    # The preference cookie wins over localStorage; give both the fixture.
    await ui.js(
        "(p) => { document.cookie = 'albedo_prefs=' "
        "+ encodeURIComponent(p) + '; path=/'; }",
        saved["albedo.prefs.v4"],
    )
    await ui.restore(saved)
    await ui.page.wait_for(role="heading", name="scrollable page")
    frame = next(
        f
        for f in await ui.page.frames()
        if f"/frame/{artifact['data']['artifact']}." in f["url"]
    )
    cdp = await ui.page.frame_cdp(frame["id"])
    world = await cdp.send(
        "Page.createIsolatedWorld",
        {"frameId": frame["id"], "worldName": "scroll-check"},
    )
    context_id = world["executionContextId"]
    pointer = await ui.js(
        "() => getComputedStyle("
        "document.querySelector('.window-slot .artifact iframe')"
        ").pointerEvents"
    )
    assert (pointer != "none") == enabled, (width, density, zoom, pointer)
    before = await _eval_in_world(cdp, context_id, "scrollY")
    box = await ui.js(
        "() => document.querySelector("
        "'.window-slot .artifact iframe'"
        ").getBoundingClientRect().toJSON()"
    )
    x, y = await _dispatch_touch_scroll(ui, box)
    after = await _eval_in_world(cdp, context_id, "scrollY")
    assert (after > before) == enabled, (width, density, zoom, before, after)
    await _check_wheel_behavior(ui, cdp, context_id, x, y, after, enabled=enabled)
    if (width, density, zoom) == (900, 3, 0.5):
        await _check_live_density_change(ui, width)
    assert not await ui.errors(), await ui.errors()
    await ui.shot(f"artifact-{width}-{density}x-{zoom}")
    print(
        f"PASS {width}px {density}x zoom={zoom}: "
        f"scroll {before} -> {after}; input={enabled}"
    )


async def check(ui: kit.Review) -> None:
    original_size = await ui.js("() => [innerWidth, innerHeight]")
    await ui.size(900, 900)
    await ui.fresh("canvas")
    await ui.open_chat("hello chat")
    await ui.say("w0", "make a scrollable artifact")
    await ui.page.wait_for(role="heading", name="scrollable page", timeout=30)

    saved, key, board = await asyncio.wait_for(_wait_persisted_artifact(ui), timeout=10)
    artifact = next(w for w in board["windows"].values() if w["type"] == "artifact")
    placed = next(
        p
        for p in board["root"]["children"]
        if p["tile"].get("window") == artifact["id"]
    )
    # Keep the page wholly on screen; this test is about its input, not layout.
    board["root"]["children"] = [{**placed, "x": 0, "y": 0}]
    saved["albedo.rail"] = "closed"
    prefs = json.loads(saved["albedo.prefs.v4"])
    prefs["canvasOnPhone"] = True

    try:
        for width, density, zoom, enabled, dark in _DENSITY_CASES:
            await _run_density_case(
                ui,
                saved,
                key,
                board,
                prefs,
                artifact,
                width,
                density,
                zoom,
                enabled=enabled,
                dark=dark,
            )
    finally:
        await ui.page.cdp.send("Emulation.clearDeviceMetricsOverride")
        await ui.page.cdp.send("Emulation.setTouchEmulationEnabled", {"enabled": False})
        await ui.size(*original_size)
