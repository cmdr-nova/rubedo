"""Saved persona policies must reopen intact after canceling an unsaved edit.

Run ``await check(ui)`` with a fresh seeded Review from kit.py.
"""

from kit import Review, tools


async def check(ui: Review) -> None:
    async def click(name: str) -> None:
        snapshot = await ui.page.observe()
        await ui.page.click(tools.browser.one(snapshot, role="button", name=name))

    async def fill(name: str, value: str, *, prefix: bool = False) -> None:
        snapshot = await ui.page.observe()
        match = {"text": name} if prefix else {"name": name}
        await ui.page.fill(tools.browser.one(snapshot, role="textbox", **match), value)

    async def policy(mode: str) -> None:
        snapshot = await ui.page.observe()
        await ui.page.select(
            tools.browser.one(snapshot, role="combobox", name="Policy mode"), mode
        )

    await ui.size(1360, 950)
    await click("Settings")
    await ui.page.wait_for(role="button", name="personas")
    await click("personas")
    await ui.page.wait_for(role="button", name="New persona")
    await click("New persona")
    await fill("ID", "compaction-check")
    await fill("Name", "Compaction Check")
    await fill("Main agent instructions", "Ordinary instructions stay separate.")
    await policy("augment")
    await ui.page.wait_for(role="textbox", text="Additional instructions")
    guidance = "Preserve decisions and unresolved questions."
    await fill("Additional instructions", guidance, prefix=True)
    await click("Save revision")
    await ui.page.wait_for(role="button", name="Edit")
    await click("Edit")
    await ui.page.wait_for(role="combobox", name="Policy mode")
    await policy("replace_system")
    await ui.page.wait_for(role="textbox", text="Custom system prompt")
    await fill("Custom system prompt", "Unsaved replacement", prefix=True)
    await click("Cancel")
    await ui.page.wait_for(role="button", name="Edit")
    await click("Edit")
    await ui.page.wait_for(role="textbox", text="Additional instructions")
    actual = await ui.js("""() => {
      const labels = [...document.querySelectorAll('label')];
      return labels.find(
        label =>
          label.querySelector('textarea')
          && label.textContent.includes('Additional instructions')
      )
        .querySelector('textarea').value;
    }""")
    assert actual == guidance, actual
