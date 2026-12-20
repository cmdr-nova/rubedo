//// Browser automation: control Chrome or Chromium through CDP from Python,
//// and watch one in the web client while the kernel owns it.

import albedo_ext_browser/registry
import albedo_ext_browser/rpc
import albedo_ext_browser/service
import albedo_sdk/extension
import albedo_sdk/host

pub fn extension() -> extension.Extension {
  extension.Extension(
    "browser",
    "Control Chrome or Chromium through CDP from the kernel's Python.",
    [],
    [
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions:,
          python_modules: ["browser"],
        ),
      ),
      // The registry and the view service hold the daemon's part of the
      // view, so startup creates them and hands the routes their handle
      // (robot-docs/browser-view.md).
      extension.StartupPlugin(fn(_startup) {
        case registry.start() {
          Error(Nil) -> Error("could not start the browser view registry")
          Ok(registry) ->
            Ok([
              extension.StartedService(service.service(registry)),
              extension.StartedTool(
                extension.ToolContribution(
                  ..extension.empty_tool_contribution,
                  routes: [
                    #("browser", fn(context: host.Context, method, args) {
                      rpc.handle(
                        registry,
                        context.workspace,
                        context.session,
                        method,
                        args,
                      )
                    }),
                  ],
                ),
              ),
            ])
        }
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

const instructions =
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
  <> " The person can watch and drive the browser live from a window in albedo web, so keep it open across cells while you browse"
  <> " (reuse b and page in later cells rather than spawning a new one each time), and await b.close() only when you are done browsing."
  <> " A spawned browser closes itself after 5 minutes with no call on it and no input from the person in its view;"
  <> " spawn(idle_timeout=None) keeps it, idle_timeout=seconds changes the limit."
  <> " Failures raise BrowserError."
