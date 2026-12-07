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


async def check(ui: kit.Review) -> None:
    original_size = await ui.js("() => [innerWidth, innerHeight]")
    await ui.size(900, 900)
    await ui.fresh("canvas")
    await ui.open_chat("hello chat")
    await ui.say("w0", "make a scrollable artifact")
    await ui.page.wait_for(role="heading", name="scrollable page", timeout=30)

    async def persisted() -> tuple[dict[str, str], str, dict[str, Any]]:
        # Board saves are debounced; a visible title can precede its record.
        while True:
            saved = await ui.storage()
            active = json.loads(saved.get("albedo.boards.v1", "{}")).get("active")
            key = "albedo.board.v3:" + str(active)
            board = json.loads(saved.get(key, '{"windows":{}}'))
            if any(w["type"] == "artifact" for w in board["windows"].values()):
                return saved, key, board
            await asyncio.sleep(0.05)

    saved, key, board = await asyncio.wait_for(persisted(), timeout=10)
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
        for width, density, zoom, enabled, dark in (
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
        ):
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
                {
                    "enabled": True,
                    "maxTouchPoints": 5,
                },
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

            async def evaluate(
                expression: str, cdp: Any = cdp, world: dict[str, Any] = world
            ) -> Any:
                response = await cdp.send(
                    "Runtime.evaluate",
                    {
                        "expression": expression,
                        "contextId": world["executionContextId"],
                        "returnByValue": True,
                    },
                )
                return response["result"]["value"]

            pointer = await ui.js(
                "() => getComputedStyle("
                "document.querySelector('.window-slot .artifact iframe')"
                ").pointerEvents"
            )
            assert (pointer != "none") == enabled, (width, density, zoom, pointer)
            before = await evaluate("scrollY")
            box = await ui.js(
                "() => document.querySelector("
                "'.window-slot .artifact iframe'"
                ").getBoundingClientRect().toJSON()"
            )
            x, y = box["x"] + box["width"] / 2, box["bottom"] - 35
            await ui.page.cdp.send(
                "Input.dispatchTouchEvent",
                {"type": "touchStart", "touchPoints": [{"x": x, "y": y, "id": 0}]},
            )
            distance = min(200, box["height"] - 70)
            for n in range(1, 16):
                await ui.page.cdp.send(
                    "Input.dispatchTouchEvent",
                    {
                        "type": "touchMove",
                        "touchPoints": [{"x": x, "y": y - distance * n / 15, "id": 0}],
                    },
                )
                await asyncio.sleep(0.025)
            await ui.page.cdp.send(
                "Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []}
            )
            await asyncio.sleep(0.3)
            after = await evaluate("scrollY")
            assert (after > before) == enabled, (width, density, zoom, before, after)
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
                assert await evaluate("scrollY") > after, "mouse scrolling regressed"
            else:
                viewport = (
                    "() => document.querySelector("
                    "'.svelte-flow__viewport').style.transform"
                )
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
                assert await ui.js(viewport) != before_pan, (
                    "overview wheel did not pan the canvas"
                )

            if (width, density, zoom) == (900, 3, 0.5):

                async def pointer_is(wanted: bool) -> None:
                    while True:
                        value = await ui.js(
                            "() => getComputedStyle("
                            "document.querySelector('.window-slot .artifact iframe')"
                            ").pointerEvents"
                        )
                        if (value != "none") == wanted:
                            return
                        await asyncio.sleep(0.05)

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
                    await asyncio.wait_for(pointer_is(wanted), timeout=10)
                print("PASS live density change: 3x -> 1x -> 3x without reload")
            assert not await ui.errors(), await ui.errors()
            await ui.shot(f"artifact-{width}-{density}x-{zoom}")
            print(
                f"PASS {width}px {density}x zoom={zoom}: "
                f"scroll {before} -> {after}; input={enabled}"
            )
    finally:
        await ui.page.cdp.send("Emulation.clearDeviceMetricsOverride")
        await ui.page.cdp.send("Emulation.setTouchEmulationEnabled", {"enabled": False})
        await ui.size(*original_size)
