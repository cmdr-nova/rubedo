//// Browser automation: control Chrome or Chromium through CDP from Python.

import albedo/harness/sdk/extension

pub fn extension() -> extension.Extension {
  extension.python_module(
    "browser",
    "Control Chrome or Chromium through CDP from Python.",
    "browser",
    "b = await browser.spawn() (or await browser.connect()) controls Chrome or Chromium through CDP."
      <> " page = await b.new_page() creates a page."
      <> " On a page: await page.goto(url), snapshot = await page.observe(), browser.render(snapshot),"
      <> " await page.click(node), await page.fill(node, text),"
      <> " await page.type(text, ref=node) inserts at the caret of node, or without ref of whatever has focus (a canvas app's hidden text box, say),"
      <> " await page.select(node, value), await page.hover(node or (x, y)), await page.press(key, count=1),"
      <> " await page.wait_for(role=..., name=...) for the accessibility tree,"
      <> " await page.wait_for_change((x, y, width, height), min_change=0.02, timeout=30) until that fraction of a viewport region looks different (canvas apps), returning {waited, changed, noise_floor};"
      <> " shimmer and dither seen in its first two seconds are discounted. Pick a region larger than what you wait for (a small one makes the fraction jumpy) and estimate min_change from a screenshot: a bus entering is ~10% of the frame, a changed text line under 1%;"
      <> " and await page.screenshot(clip=(x, y, width, height), scale=1) (clip in viewport coordinates; scale=3 enlarges small text),"
      <> " which attaches the image to the cell itself and returns its saved path."
      <> " browser.find(snapshot, ...) and browser.one(snapshot, ...) locate nodes in an observation."
      <> " Use await page.click((x, y)) for coordinates, await page.drag(start, end, steps=20) for drags (observed nodes or viewport points),"
      <> " and await page.click_text(text) for a unique button/link whose accessible name contains text; none or several raises SelectionError."
      <> " await page.evaluate(source) accepts expressions, zero-argument functions, or statement bodies such as 'localStorage.clear(); return 1'."
      <> " Finish with await b.close(). Failures raise BrowserError.",
    ["python"],
  )
}
