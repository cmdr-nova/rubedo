"""Image viewer interactions through the real web client and private daemon.

HTTP tests cannot observe native dialog focus, keyboard navigation, gestures,
canvas zoom, or phone sizing. On a disposable seeded kit review (using replies.py), run
``await image_gallery_check.check(ui)``. This sends synthetic tool images and
uploads into the seed's hello chat and closes its window at the end. Captures
are saved in the review's shots directory. Always stop the review in finally.
"""

from typing import Any

import kit
from seed import operation_id


async def _frame(ui: kit.Review) -> None:
    await ui.js(
        "() => new Promise(done => "
        "requestAnimationFrame(() => requestAnimationFrame(done)))"
    )


async def _settle(ui: kit.Review) -> None:
    # Waits out the close fade, then until the springs stop moving (a
    # headless page may draw slowly enough to stretch them past a second).
    await ui.js("""() => new Promise(done => {
      const look = () => [...document.querySelectorAll('dialog .track, dialog img')]
        .map(e => e.style.transform).join();
      let last = null;
      const tick = () => {
        const now = look();
        if (now === last) return done();
        last = now;
        setTimeout(tick, 150);
      };
      setTimeout(tick, 300);
    })""")


async def _click(ui: kit.Review, role: str, name: str) -> None:
    await ui.page.wait_for(role=role, name=name, exact=True)
    if role == "link":
        await ui.js(
            """async (name) => {
          const a = [...document.querySelectorAll('a')].find(a => a.title === name);
          if (!a) return;
          a.scrollIntoView({block:'center'});
          const img = a.querySelector('img');
          if (img && !img.complete) {
            await new Promise(done => {
              img.addEventListener('load', done, {once:true});
              img.addEventListener('error', done, {once:true});
            });
          }
          a.scrollIntoView({block:'center'});
        }""",
            name,
        )
        await _frame(ui)
    await ui.page.click(await ui.page.wait_for(role=role, name=name, exact=True))


async def _touch_button(ui: kit.Review, name: str) -> None:
    await ui.page.cdp.send(
        "Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 1}
    )
    point = await ui.js(
        """(name) => {
      const b = [...document.querySelectorAll('dialog button')]
        .find(b => b.getAttribute('aria-label') === name);
      const r = b.getBoundingClientRect();
      return {x: r.x + r.width / 2, y: r.y + r.height / 2};
    }""",
        name,
    )
    await ui.page.cdp.send(
        "Input.dispatchTouchEvent", {"type": "touchStart", "touchPoints": [point]}
    )
    await ui.page.cdp.send(
        "Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []}
    )
    await _frame(ui)


async def _viewer_state(ui: kit.Review) -> Any:
    await _frame(ui)
    return await ui.js("""() => {
      const d = document.querySelector('dialog[aria-label="Image viewer"]');
      if (!d) return null;
      const image = d.querySelector('li:not([aria-hidden="true"]) img');
      const r = image.getBoundingClientRect(), v = d.querySelector('.viewport');
      const count = d.querySelector('[aria-live]')
        .textContent.replace(/\\s+/g, ' ').trim();
      const fits = (
        r.x >= -1 && r.y >= -1
        && r.right <= innerWidth + 1 && r.bottom <= innerHeight + 1
      );
      return {count,
        src:image.src, focus:d.contains(document.activeElement),
        fits,
        loaded:image.complete && image.naturalWidth > 0 && r.width > 0,
        zoomed:v.classList.contains('zoomed'),
        center:[r.x + r.width / 2, r.y + r.height / 2]};
    }""")


async def _check_viewport_matrix(ui: kit.Review, shots: list[str]) -> None:
    for width, height, theme in [
        (1440, 900, "light"),
        (1440, 900, "dark"),
        (390, 844, "light"),
        (390, 844, "dark"),
    ]:
        await ui.key("Escape")
        assert await _viewer_state(ui) is None
        assert (await ui.focused())["label"] == "Tool image #1"
        await ui.size(width, height)
        await _frame(ui)
        if width <= 760 and not await ui.js(
            "() => !![...document.querySelectorAll('.pictures a')]"
            ".some((a) => !a.closest('.window-parking'))"
        ):
            await ui.page.click_text("hello chat")
        await ui.palette("theme: " + theme)
        await _click(ui, "link", "Tool image #1")
        if width == 390:
            await _touch_button(ui, "Next image")
        else:
            await _click(ui, "button", "Next image")
        await _settle(ui)
        current = await _viewer_state(ui)
        assert current["fits"] and current["loaded"], current
        shots.append(await ui.shot(f"gallery-{width}-{theme}-second"))
        if width == 390:
            await _touch_button(ui, "Close image viewer")
        else:
            await _click(ui, "button", "Close image viewer")
        await _settle(ui)
        assert await _viewer_state(ui) is None
        assert (await ui.focused())["label"] == "Tool image #1"
        shots.append(await ui.shot(f"gallery-{width}-{theme}-closed"))
        await _click(ui, "link", "Tool image #1")


async def _check_options_menu(ui: kit.Review, shots: list[str]) -> None:
    # The options menu's original action really opens the same authenticated URL.
    original = (await _viewer_state(ui))["src"]
    await _click(ui, "button", "Image options")
    shots.append(await ui.shot("gallery-menu"))
    assert await ui.js("() => document.activeElement?.getAttribute('role') === 'menu'")
    await ui.key("ArrowDown")
    assert await ui.js(
        "() => document.activeElement?.textContent.trim() === 'Open original'"
    )
    targets = await ui.page.cdp.send("Target.getTargets")
    known = {target["targetId"] for target in targets["targetInfos"]}
    await _click(ui, "menuitem", "Open original")
    await _frame(ui)
    targets = await ui.page.cdp.send("Target.getTargets")
    opened = [
        target for target in targets["targetInfos"] if target["targetId"] not in known
    ]
    try:
        assert len(opened) == 1 and opened[0]["url"] == original, opened
    finally:
        for target in opened:
            await ui.page.cdp.send(
                "Target.closeTarget", {"targetId": target["targetId"]}
            )


async def _check_uploaded_and_teardown(ui: kit.Review) -> None:
    await ui.key("Escape")
    await _settle(ui)
    await ui.size(1440, 900)
    await ui.page.cdp.send("Emulation.setTouchEmulationEnabled", {"enabled": False})
    await _frame(ui)
    await ui.page.wait_for(role="link", name="Tool image #1", exact=True)
    # Upload two genuine stored image payloads through the input API. The new
    # strip must not absorb the tool images above it.
    session = (await ui.window("w0"))["id"].removeprefix("session:")
    result = await ui.js(
        """async (session, id) => {
      const anchors = [...document.querySelectorAll('.pictures a')].slice(0, 2);
      const images = await Promise.all(anchors.map(async a => {
        const bytes = new Uint8Array(await (await fetch(a.href)).arrayBuffer());
        return {mime_type:'image/png', data:btoa(String.fromCharCode(...bytes))};
      }));
      if (images.length !== 2) {
        throw new Error("Expected two stored images before upload");
      }
      const r = await fetch(`/api/sessions/${session}/inputs/${id}`, {
        method: 'PUT',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({
          kind: 'message', text: 'Uploaded review panels', images,
        }),
      });
      return r.status;
    }""",
        session,
        operation_id(),
    )
    assert result == 202, result
    await _click(ui, "link", "Image #1")
    assert (await _viewer_state(ui))["count"] == "Image 1 of 2"
    await ui.key("ArrowRight")
    assert (await _viewer_state(ui))["count"] == "Image 2 of 2"
    # A vertical drag past the threshold dismisses.
    x, y = (await _viewer_state(ui))["center"]
    await ui.drag((x, y), (x, y + 240))
    await _settle(ui)
    assert await _viewer_state(ui) is None
    assert (await ui.focused())["label"] == "Image #1"

    # Modified/context activation must remain a real anchor route. Cancel the
    # default only in the probe so the check does not leave browser tabs behind.
    flags = await ui.js("""() => {
      const a = document.querySelector('.pictures a');
      const results = [];
      document.addEventListener(
        'click',
        e => {results.push(!e.defaultPrevented); e.preventDefault()},
        {once:true}
      );
      a.dispatchEvent(new MouseEvent(
        'click', {bubbles:true, cancelable:true, ctrlKey:true}
      ));
      const context = new MouseEvent('contextmenu', {bubbles:true, cancelable:true});
      a.dispatchEvent(context);
      return {
        modified: results[0],
        context: !context.defaultPrevented,
        href: a.href,
        target: a.target,
      };
    }""")
    assert flags["modified"] and flags["context"] and flags["target"] == "_blank", flags
    assert await _viewer_state(ui) is None
    await ui.say("w0", "gallery markdown")
    await ui.page.wait_for(role="link", name="remote image", exact=True)
    assert await ui.js(
        """() => !document.querySelector('img[src="https://example.com/evidence.png"]')"""
    )
    assert await ui.js(
        "() => [...document.querySelectorAll('a')]"
        ".find(a=>a.textContent==='normal link').href === 'https://example.com/'"
    )

    await _click(ui, "link", "Image #1")
    # Exercise actual Svelte owner teardown while its modal is open. A native
    # dialog moved out of a zoomed canvas must not survive the removed window.
    await ui.js(
        "() => document.querySelector('.window [aria-label=\"Close window\"]').click()"
    )
    await _frame(ui)
    assert await _viewer_state(ui) is None
    assert not await ui.js(
        """() => !!document.querySelector('dialog[aria-label="Image viewer"]')"""
    )


async def check(ui: kit.Review) -> list[str]:
    shots: list[str] = []
    await ui.size(1440, 900)
    await ui.media(reduced_motion=True)
    await ui.open_chat("hello chat")
    await ui.say("w0", "image gallery please")
    await ui.page.wait_for(role="link", name="Tool image #1", exact=True)

    # Real show_image results, including a portrait and landscape. No extra tab.
    before = await ui.page.cdp.send("Target.getTargets")
    await _click(ui, "link", "Tool image #1")
    assert (await _viewer_state(ui))["count"] == "Tool image 1 of 3"
    assert (await _viewer_state(ui))["focus"]
    await _settle(ui)
    await ui.key("Escape")
    await _settle(ui)
    assert (await ui.focused())["label"] == "Tool image #1"
    await ui.key("Enter")
    assert (await _viewer_state(ui))["count"] == "Tool image 1 of 3"
    # The carousel stops at its ends, like the Bluesky viewer.
    await ui.key("ArrowLeft")
    assert (await _viewer_state(ui))["count"] == "Tool image 1 of 3"
    await ui.key("ArrowRight")
    await ui.key("ArrowLeft")
    await _click(ui, "button", "Next image")
    assert (await _viewer_state(ui))["count"] == "Tool image 2 of 3"
    await _settle(ui)

    # Double-click zooms around the pointer and back; ctrl-wheel zooms too.
    x, y = (await _viewer_state(ui))["center"]
    await ui.click(x, y, count=2)
    await _settle(ui)
    assert (await _viewer_state(ui))["zoomed"]
    shots.append(await ui.shot("gallery-zoomed"))
    await ui.click(x, y, count=2)
    await _settle(ui)
    assert not (await _viewer_state(ui))["zoomed"]
    await ui.wheel(x, y, 0, -120, mods=kit.CTRL)
    await _settle(ui)
    assert (await _viewer_state(ui))["zoomed"]
    await ui.click(x, y, count=2)
    await _settle(ui)
    # A sideways drag pages; a short one springs back.
    await ui.drag((x + 200, y), (x - 300, y))
    await _settle(ui)
    assert (await _viewer_state(ui))["count"] == "Tool image 3 of 3"
    await ui.drag((x, y), (x + 40, y))
    await _settle(ui)
    assert (await _viewer_state(ui))["count"] == "Tool image 3 of 3"
    await ui.drag((x - 200, y), (x + 300, y))
    await _settle(ui)
    assert (await _viewer_state(ui))["count"] == "Tool image 2 of 3"
    for _ in range(8):
        await ui.key("Tab")
        # Native dialogs may hand Tab to browser chrome (BODY in headless CDP),
        # but never to another control in the inert chat.
        assert (await _viewer_state(ui))["focus"] or (await ui.focused())[
            "tag"
        ] == "BODY"
    after = await ui.page.cdp.send("Target.getTargets")
    assert len(before["targetInfos"]) == len(after["targetInfos"])

    await _check_viewport_matrix(ui, shots)
    await _check_options_menu(ui, shots)
    await _check_uploaded_and_teardown(ui)
    assert not await ui.errors(), await ui.errors()
    return shots
