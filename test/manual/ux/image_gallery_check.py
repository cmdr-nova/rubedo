"""Image viewer interactions through the real web client and private daemon.

HTTP tests cannot observe native dialog focus, keyboard navigation, canvas zoom,
or phone sizing. On a disposable seeded kit review (using replies.py), run
``await image_gallery_check.check(ui)``. This sends synthetic tool images and
uploads into the seed's hello chat and closes its window at the end. Captures
are saved in the review's shots directory. Always stop the review in finally.
"""

from __future__ import annotations

import kit
from seed import operation_id


async def check(ui: kit.Review) -> list[str]:
    shots = []
    await ui.size(1440, 900)
    await ui.media(reduced_motion=True)
    await ui.open_chat("hello chat")
    await ui.say("w0", "image gallery please")
    await ui.page.wait_for(role="link", name="Tool image #1", exact=True)

    async def click(role, name):
        await ui.page.wait_for(role=role, name=name, exact=True)
        if role == "link":
            await ui.js(
                """async (name) => {
              const a = [...document.querySelectorAll('a')].find(a => a.title === name);
              if (!a) return;
              a.scrollIntoView({block:'center'});
              const img = a.querySelector('img');
              if (img && !img.complete) await new Promise(done => { img.addEventListener('load', done, {once:true}); img.addEventListener('error', done, {once:true}); });
              a.scrollIntoView({block:'center'});
            }""",
                name,
            )
            await frame()
        await ui.page.click(await ui.page.wait_for(role=role, name=name, exact=True))

    async def frame():
        await ui.js(
            "() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))"
        )

    async def touch_button(name):
        await ui.page.cdp.send(
            "Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 1}
        )
        point = await ui.js(
            """(name) => {
          const b = [...document.querySelectorAll('dialog button')].find(b => b.getAttribute('aria-label') === name);
          const r = b.getBoundingClientRect(); return {x:r.x+r.width/2, y:r.y+r.height/2};
        }""",
            name,
        )
        await ui.page.cdp.send(
            "Input.dispatchTouchEvent", {"type": "touchStart", "touchPoints": [point]}
        )
        await ui.page.cdp.send(
            "Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []}
        )
        await frame()

    async def state():
        await frame()
        return await ui.js("""() => {
          const d = document.querySelector('dialog[aria-label="Image viewer"]');
          if (!d) return null;
          const image = d.querySelector('img'), r = d.getBoundingClientRect();
          return {count:d.querySelector('header span').textContent.trim(),
            src:image.src, original:d.querySelector('a').href,
            target:d.querySelector('a').target, focus:d.contains(document.activeElement),
            fits:r.x >= -1 && r.y >= -1 && r.right <= innerWidth + 1 && r.bottom <= innerHeight + 1,
            imageFits:image.getBoundingClientRect().height <= d.querySelector('.image').clientHeight + 1,
            loaded:image.complete && image.naturalWidth > 0};
        }""")

    # Real show_image results, including a portrait and landscape. No extra tab.
    before = await ui.page.cdp.send("Target.getTargets")
    await click("link", "Tool image #1")
    assert (await state())["count"] == "Tool image 1 of 3"
    assert (await ui.focused())["label"] == "Close image viewer"
    await ui.key("Escape")
    assert (await ui.focused())["label"] == "Tool image #1"
    await ui.key("Enter")
    assert (await state())["count"] == "Tool image 1 of 3"
    await ui.key("ArrowLeft")
    assert (await state())["count"] == "Tool image 3 of 3"
    await ui.key("ArrowRight")
    await click("button", "Next image")
    assert (await state())["count"] == "Tool image 2 of 3"
    for _ in range(8):
        await ui.key("Tab")
        # Native dialogs may hand Tab to browser chrome (BODY in headless CDP),
        # but never to another control in the inert chat.
        assert (await state())["focus"] or (await ui.focused())["tag"] == "BODY"
    after = await ui.page.cdp.send("Target.getTargets")
    assert len(before["targetInfos"]) == len(after["targetInfos"])

    for width, height, theme in [
        (1440, 900, "light"),
        (1440, 900, "dark"),
        (390, 844, "light"),
        (390, 844, "dark"),
    ]:
        await ui.key("Escape")
        assert await state() is None
        assert (await ui.focused())["label"] == "Tool image #1"
        await ui.size(width, height)
        await frame()
        if width <= 760 and not await ui.js(
            "() => !!document.querySelector('.pictures a')"
        ):
            await ui.page.click_text("hello chat")
        await ui.palette("theme: " + theme)
        await click("link", "Tool image #1")
        if width == 390:
            await touch_button("Next image")
        else:
            await click("button", "Next image")
        current = await state()
        assert current["fits"] and current["imageFits"] and current["loaded"], current
        assert current["src"] == current["original"] and current["target"] == "_blank"
        shots.append(await ui.shot(f"gallery-{width}-{theme}-second"))
        if width == 390:
            await touch_button("Close image viewer")
        else:
            await click("button", "Close image viewer")
        assert await state() is None
        assert (await ui.focused())["label"] == "Tool image #1"
        shots.append(await ui.shot(f"gallery-{width}-{theme}-closed"))
        await click("link", "Tool image #1")

    # The explicit original action really opens the same authenticated URL.
    original = (await state())["original"]
    targets = await ui.page.cdp.send("Target.getTargets")
    known = {target["targetId"] for target in targets["targetInfos"]}
    await click("link", "Open original ↗")
    await frame()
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
    await ui.key("Escape")
    await ui.size(1440, 900)
    await ui.page.cdp.send("Emulation.setTouchEmulationEnabled", {"enabled": False})
    await frame()
    await ui.page.wait_for(role="link", name="Tool image #1", exact=True)
    # Upload two genuine stored image payloads through the input API. The new
    # strip must not absorb the tool images above it.
    session = (await ui.window("w0"))["id"].removeprefix("session:")
    result = await ui.js(
        """async (session, id) => {
      const images = await Promise.all([...document.querySelectorAll('.pictures a')].slice(0, 2).map(async a => {
        const bytes = new Uint8Array(await (await fetch(a.href)).arrayBuffer());
        return {mime_type:'image/png', data:btoa(String.fromCharCode(...bytes))};
      }));
      if (images.length !== 2) throw new Error("Expected two stored images before upload");
      const r = await fetch(`/api/sessions/${session}/inputs/${id}`, {method:'PUT',
        headers:{'Content-Type':'application/json'}, body:JSON.stringify({kind:'message', text:'Uploaded review panels', images})});
      return r.status;
    }""",
        session,
        operation_id(),
    )
    assert result == 202, result
    await click("link", "Image #1")
    assert (await state())["count"] == "Image 1 of 2"
    await ui.key("ArrowRight")
    assert (await state())["count"] == "Image 2 of 2"
    await ui.key("Escape")
    assert (await ui.focused())["label"] == "Image #1"

    # Modified/context activation must remain a real anchor route. Cancel the
    # default only in the probe so the check does not leave browser tabs behind.
    flags = await ui.js("""() => {
      const a = document.querySelector('.pictures a');
      const results = [];
      document.addEventListener('click', e => {results.push(!e.defaultPrevented); e.preventDefault()}, {once:true});
      a.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true, ctrlKey:true}));
      const context = new MouseEvent('contextmenu', {bubbles:true, cancelable:true});
      a.dispatchEvent(context);
      return {modified:results[0], context:!context.defaultPrevented, href:a.href, target:a.target};
    }""")
    assert flags["modified"] and flags["context"] and flags["target"] == "_blank", flags
    assert await state() is None
    await ui.say("w0", "gallery markdown")
    await ui.page.wait_for(role="link", name="remote image", exact=True)
    assert await ui.js(
        """() => !document.querySelector('img[src="https://example.com/evidence.png"]')"""
    )
    assert await ui.js(
        "() => [...document.querySelectorAll('a')].find(a=>a.textContent==='normal link').href === 'https://example.com/'"
    )

    await click("link", "Image #1")
    # Exercise actual Svelte owner teardown while its modal is open. A native
    # dialog moved out of a zoomed canvas must not survive the removed window.
    await ui.js(
        """() => document.querySelector('.window [aria-label="Close window"]').click()"""
    )
    await frame()
    assert await state() is None
    assert not await ui.js(
        """() => !!document.querySelector('dialog[aria-label="Image viewer"]')"""
    )
    assert not await ui.errors(), await ui.errors()
    return shots
