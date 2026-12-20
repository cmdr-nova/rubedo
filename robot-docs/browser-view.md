# Browser view

The browser extension can stream a browser the session's Python kernel opened
into the web client, and let a person drive that browser with the mouse and
keyboard. The agent keeps its own CDP connection and coordinates; the view is a
second client beside it.

## Pieces

[`browser.register`](../python/albedo_plugins/browser/hooks.py) and
`browser.unregister` are host calls the kernel makes after a successful
`browser.spawn()` or `browser.connect()`, and again when the browser closes or
the kernel shuts down. Registration is best effort: a call that fails leaves the
browser API unchanged, and the view is simply unavailable.

[`rpc.gleam`](../extensions/browser/src/albedo_ext_browser/rpc.gleam) accepts
those calls. It registers only a `ws://` endpoint on `127.0.0.1`, `localhost`,
or `[::1]` with a port, and only while the session's workspace is local. A
remote session's kernel runs on another machine, so its loopback address is not
this daemon's, and the registration is refused.

[`registry.gleam`](../extensions/browser/src/albedo_ext_browser/registry.gleam)
keeps one table per daemon, keyed by session, of at most eight browsers. It
holds the endpoint, which is never sent to a client, and forgets a session once
its last browser is gone. The table lives in daemon memory. A detached kernel
and its Chrome outlive a daemon restart, so the browser package registers every
live browser again, under the same id, from the `api.on_attach` hook the kernel
runs after each attach of a daemon
([`albedo_api.PythonApi`](../python/albedo_api.py)). A restarted daemon
reattaches published kernels, so their browsers reappear without a turn.

[`service.gleam`](../extensions/browser/src/albedo_ext_browser/service.gleam)
serves the routes below and relays one view per WebSocket connection.

## Idle close

By default, browsers started with `browser.spawn()` close after five idle
minutes. Set `idle_timeout` in seconds to change that interval.
[`close_when_idle`](../python/albedo_plugins/browser/session.py) runs as one
task per spawned browser on the kernel's event loop, which keeps running between
cells. A browser from `browser.connect()` is never closed this way, and
`spawn(idle_timeout=None)` turns it off.

Use is either of these:

- A command or wait the kernel runs on the browser's connection.
  [`Connection.using`](../python/albedo_plugins/browser/transport.py) marks each
  CDP command and each `Subscription.next`, and `page.wait_for` and
  `page.wait_for_change` hold it for their whole wait, so a long wait with polls
  further apart than the limit still counts. Commands started by CDP events,
  such as an iframe's setup, run in the reader's context and are not use, so a
  page that keeps loading frames does not hold its browser open.
- A person's input in the browser's web view. The relay stamps the registry with
  the daemon's monotonic time, at most once a second, when it forwards `mouse`,
  `key`, `text`, `navigate`, `history` or `reload`. The view's own traffic
  (`ack`, `ping`, `resize`, `target`) and an open view nobody touches are not
  use. Once the kernel has been idle for the limit, it asks `browser.activity`
  how long ago that input was.

A daemon that does not answer `browser.activity` keeps the browser, and the
kernel asks again a minute later. A daemon restart forgets the stamps, so input
from just before a restart does not count. After an idle close, the page and
browser calls name the reason instead of a lost connection.

## Routes

| Route                                                    | Answer                                             |
| -------------------------------------------------------- | -------------------------------------------------- |
| `GET /extensions/browser/sessions`                       | `{"sessions": [session_id]}`                       |
| `GET /extensions/browser/sessions/{session_id}`          | `{"browsers": [{"id", "owned", "registered_at"}]}` |
| `GET /extensions/browser/view/{session_id}/{browser_id}` | WebSocket upgrade                                  |

`GET /extensions/browser/sessions` lists every session holding a browser, so the
web client shows a session window's browser list only where there is one, with
one request for all of its windows. All require the `browser` extension enabled
and the daemon token, like other extension services. `albedo web` reaches them
under `/api/extensions/browser/`. An unregistered browser answers 404.

[The contract](../docs/openapi.yaml) has the schemas, refusals, and the
WebSocket protocol. `browser_id` is the id the kernel chose, 1 to 64 letters,
digits, `-`, or `_`.

## The relay

Each view connection opens
[`python/runtime/services/albedo_browser_view.py`](../python/runtime/services/albedo_browser_view.py)
beside the kernel's own Python scripts, through
[`sdk/helper.open`](../packages/albedo_sdk/src/albedo_sdk/helper.gleam). The
daemon is a checked pipe between that helper and the WebSocket:

- A helper packet starts with `0x00` for a UTF-8 JSON text frame, or `0x01` for
  a binary frame forwarded as it is. `0x02` and a UTF-8 detail report that the
  browser itself is gone: the daemon drops the registration first, then sends
  `{"type": "closed"}` and ends the socket. The report is a packet rather than
  an exit status because a client that hangs up on hearing `closed` would
  otherwise end the socket before the daemon saw the helper exit, leaving a dead
  browser listed for the next viewer to retry.
- A client text frame is forwarded verbatim only when it is at most 64 KiB and
  is a JSON object whose `type` is one of `ack`, `resize`, `target`, `mouse`,
  `key`, `text`, `navigate`, `history`, `reload`, or `ping`. Anything else
  answers `{"type": "error"}` and is not forwarded. Binary client frames are
  ignored.
- Closing the WebSocket closes the port, and the helper exits on stdin EOF. A
  helper that exits without reporting the browser gone (a fault) ends the socket
  with `{"type": "closed"}` and keeps the registration, so the next viewer can
  try again. A helper that cannot start keeps it too.
- The daemon sends `{"type": "pong"}` every 15 s.

The relay takes the browser's endpoint from the environment
(`ALBEDO_BROWSER_VIEW_ENDPOINT`), because `helper.open` starts a helper with its
script and environment and no extra arguments. The helper also accepts the
endpoint as its first argument, which is how the harness test runs it.

## The helper

The helper is a small CDP client for one browser-level endpoint. It attaches to
a page target with `Target.attachToTarget` (`flatten: true`), enables `Page`,
and starts a JPEG screencast at quality 70, at most 1280 by 800 device pixels
until the client resizes. It follows `Target.setDiscoverTargets` for popups and
keeps watching the current page unless it closes or is blank, in which case a
new page becomes the view. At attach time it prefers a page with an address and
an attached controller (the agent's), then the latest listed. Discovery does not
report targets in creation order, and a fresh browser keeps an idle
`about:blank` tab beside the agent's page, so taking the last listed target
could show the idle tab while input went to it.

`{"type": "resize"}` restarts the screencast with `maxWidth`/`maxHeight` = the
client's CSS size times `dpr`, clamped to 64 and 2560. It does not change the
page's viewport, so the agent's coordinates stay where they were.

Chrome sends one screencast frame and waits for `Page.screencastFrameAck`. The
helper acknowledges each frame as it arrives, so Chrome draws at its own pace
rather than once per client round trip. Toward the client it keeps one frame in
flight until the client's `{"type": "ack", "seq"}`; frames that arrive meanwhile
replace each other, and the newest is sent on the ack, so a slow viewer gets
fewer frames, never stale ones. The daemon's binary frame carries the frame's
metadata and JPEG exactly as [the contract](../docs/openapi.yaml) describes.

The first message is always `ready`. Chrome can deliver the first screencast
frame before the helper has announced, so a frame that arrives before `ready`
waits and goes out right after it. Do not drop such a frame: Chrome sends the
next one only when the page changes.

The commands map onto CDP as follows:

| Client     | CDP                                                                                      |
| ---------- | ---------------------------------------------------------------------------------------- |
| `ack`      | none: releases the next frame to the client                                              |
| `resize`   | `Page.stopScreencast`, `Page.startScreencast`                                            |
| `target`   | `Target.detachFromTarget`, `Target.attachToTarget`, `Target.activateTarget`              |
| `mouse`    | `Input.dispatchMouseEvent` (`mouseMoved`, `mousePressed`, `mouseReleased`, `mouseWheel`) |
| `key`      | `Input.dispatchKeyEvent` (`keyDown` with text, `rawKeyDown` without, `keyUp`)            |
| `text`     | `Input.insertText`                                                                       |
| `navigate` | `Page.navigate`, for `http(s)` addresses and `about:blank` only                          |
| `history`  | `Page.getNavigationHistory`, `Page.navigateToHistoryEntry`                               |
| `reload`   | `Page.reload`                                                                            |
| `ping`     | a `pong` text frame                                                                      |

The helper sends no other protocol traffic. A command that fails answers
`{"type": "error"}` and the view continues.

The lock a person sees on the window is the web client's: a locked view sends no
input commands. The daemon does not police which client may type.

## Tests

[`extensions/browser/test/albedo_ext_browser/registry_test.gleam`](../extensions/browser/test/albedo_ext_browser/registry_test.gleam)
keeps, lists, and forgets browsers through the registry's own calls, checks the
eight-browser limit, and keeps a viewer's input only while its browser is
registered. It is the regression for a registry whose subject the caller owned:
every call then landed in the caller's mailbox and went unanswered.

[`test/harness/browser/browser_view_test.py`](../test/harness/browser/browser_view_test.py)
runs the helper against an installed headless Chrome. It checks the `ready`
message, a frame's metadata and JPEG, that an `ack` releases the next frame,
that a click and `Input.insertText` change an input on the page, that closing
the browser reports it gone, and that closing the helper's stdin exits it. Its
`FirstMessageTest` needs no Chrome. It runs the helper against a scripted CDP
peer that sends the first frame in the same write as the reply that starts the
screencast, and checks that `ready` still comes first and the frame follows.

[`test/harness/browser/browser_idle_test.py`](../test/harness/browser/browser_idle_test.py)
checks with a fake clock that a command or wait is use and a command an event
started is not, that the idle task waits for both the kernel and a viewer and
keeps the browser while the daemon does not answer, and, against an installed
headless Chrome, that a wait polling further apart than the limit holds the
browser open and that it then closes, removes its profile and names the reason.

[`extensions/browser/e2e/browser_view_test.py`](../extensions/browser/e2e/browser_view_test.py)
covers the wiring that exists only in the assembled daemon: a cell's
`browser.spawn()` registers, the list never shows the endpoint, the WebSocket
relay streams frames and carries a click and text into the page, the daemon
refuses a command outside its list, and a browser killed under the kernel is
dropped from the list before a viewer that hangs up on `closed` could leave it
behind. It also checks that a viewer's mouse keeps an idle spawned browser open
past the kernel's own idle limit, and that the browser closes once that input
stops.
