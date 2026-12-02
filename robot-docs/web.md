# Web client

The Svelte client in [`web/`](../web/src/App.svelte) uses either the local web
gateway or a paired iroh connection to the daemon. It shares session behavior
with the [terminal client](tui.md).

## Server and authentication

[`albedo web`](../cli/internal/cli/web.go) runs the `albedo-web` executable
beside it. That executable starts the gateway or connects to a gateway already
running, and it accepts the same options when you run it directly.
[`webui.Server`](../cli/internal/webui/server.go) serves the built client. When
sign-in is on, the server signs a browser in with a launch key and sets an
HTTP-only, same-site cookie. `--new-link` replaces that key. A gateway without
sign-in reads no key and creates none. Both modes check the request host and the
origin of API requests. Hosts and origins compare in the form a browser writes
them. See [`origin.go`](../cli/internal/webui/origin.go). The form is lower
case, it drops the scheme's default port, and it writes an IPv6 literal in the
compressed form from the URL Standard. A `--public-url` that names `[0:0::1]`
therefore matches the `[::1]` a browser sends.

The browser calls `/api`. The server removes that prefix, strips browser
credentials and origin headers, and adds the daemon bearer token before it
forwards the request. The daemon token stays in the gateway. A page script can
make API requests whenever its browser can reach the gateway. The server's
content security policy and the client's handling of untrusted transcript
content are therefore security boundaries. Static files come from disk on each
request. `appPolicy` lives in the running `albedo-web` binary, and its
`script-src` includes `'wasm-unsafe-eval'` for the WebAssembly Markdown
renderer.

The [gateway command](../cli/internal/cli/web.go) picks the listen address.
`--no-auth` overrides the automatic sign-in rule. Under that rule, a
loopback-only gateway skips sign-in unless a public URL or Tailscale HTTPS
publishes the listener. `--public-url` adds an allowed host and origin for a
proxy and sets the printed link. `--bind-url` sets the socket address. When a
wildcard bind reaches more interfaces,
[`Access`](../cli/internal/webui/access.go) allows known local IP addresses and
configured names as request hosts. Allowed networks still filter which source
addresses can connect. Read the operator settings in
[Choose the listen address](../docs/web.md#choose-the-listen-address). The
[CLI config package](../cli/internal/config/web.go) resolves flag, environment,
and file values. A gateway without sign-in and without `--public-url` refuses a
request that carries `Forwarded`, `X-Forwarded-*`, or `X-Real-IP`. See the check
in [`server.go`](../cli/internal/webui/server.go).

[`backgroundWeb`](../cli/internal/cli/web_background.go) reuses a live gateway
from the same build. Each gateway records the SHA-256 of its own executable as
`build` in `web.json`, and the web files directory it serves as `web_dist`. A
detached gateway is also out of date when it serves another directory than
[`selectWebDist`](../cli/internal/cli/web_upgrade.go) picks now, since an update
can change only the web files. The staleness check, the launch, and the check
after the start share that selection. For a gateway from another build, the CLI
stops the detached process and starts it again with its recorded options, port,
and key, serving the selected web files. See
[`web_upgrade.go`](../cli/internal/cli/web_upgrade.go). A bind URL with port 0
stays in `web.json` as the selection, and `port` records the port the gateway
bound. A replacement of that listener receives the bound port through the hidden
`--replace-port` flag, which only stands in for port 0, so the links keep
working and `web.json` still matches `web.toml`. A fresh start asks for any free
port. The CLI signals a process only after that process proves it owns
`web.json`. It proves ownership by answering a challenge at `/.albedo/gateway`
with the secret from `web.json`. A gateway that cannot prove ownership stays
running. That case covers a gateway from a release before this check, a gateway
in the foreground, a gateway under a service manager, and another process on the
recorded port. The refusal is a `handStopError` in
[`detached.go`](../cli/internal/cli/detached.go) that names the case from the
record, and the unit for a service gateway when the CLI finds one. Every case
points to the one procedure in
[Stop a gateway by hand](../docs/web.md#stop-a-gateway-by-hand). Link to that
section rather than repeating it. A replacement never reaches beyond loopback
without sign-in unless the recorded gateway already did. A sign-in link goes
only to a listener that proves it is the recorded gateway.
[`printRunningWebLinks`](../cli/internal/cli/web_background.go) checks the proof
before it reads `web-key` or opens a browser, for attach, a new start, and the
service paths. A gateway in the foreground passes that check even though the CLI
does not replace it. The key then goes only to an address that proved itself
through that address: `printWebLinks` sends the challenge through the public
origin, the tailnet name, and each network address at once, each within the
identity client's two-second timeout. `planWebLinks` prints an address that
fails without the key and adds the signed direct link. The browser opens the
main link when it is proven and the direct link otherwise. The QR code shows the
first proven link another device can reach, or nothing. A foreground gateway
prints its links only once it serves, so its own addresses can answer. Do not
put the key in a link to an address that has not answered the challenge. A
gateway without sign-in does not hold the key, so `--new-link` revokes the key
behind it without a restart, but only after it proves it wrote `web.json`
([`provenKeyless`](../cli/internal/cli/web_background.go)). An unproven record
that claims no sign-in leaves the key in place.

[`stopGateway`](../cli/internal/cli/detached.go) is the only way the web
commands stop a recorded gateway: `--stop`, `--new-link`, an automatic
replacement, a declared service's stop, and the handoff from a detached gateway
to `--save`. On Linux it opens a pidfd for the recorded PID before it checks the
proof, and sends `SIGTERM`, and `SIGKILL` after the grace period, through that
pidfd. A process that takes the PID later gets no signal. Where no pidfd exists,
it sends the proven gateway a stop request at `/.albedo/gateway`, signed with
the secret and a one-time nonce from the gateway, and does not escalate. A nonce
carries its issue time and an HMAC under the secret, so handing one out stores
nothing, and any client may ask for nonces without displacing the CLI's. The
gateway remembers a nonce only once it is redeemed, until it expires a minute
after issue. The gateway flushes its acknowledgement before it closes its
connections. A request that gets no answer may still have stopped the gateway,
so the CLI then waits for the process to exit as it does after an
acknowledgement. It watches for that exit from before it sends the request:
through kqueue's `EVFILT_PROC` and `NOTE_EXIT` on macOS and the BSDs in
[`detached_kqueue.go`](../cli/internal/cli/detached_kqueue.go), and through a
pidfd on Linux. The watch follows the process, so a zombie counts as exited and
a process that takes the PID does not. Elsewhere the CLI waits for the PID to
disappear, and a zombie or reused PID leaves the exit not established. It
reports one of three outcomes: the gateway exited, it was killed and its exit
was confirmed, or its exit was not established. A replacement starts after
either confirmed exit. When the exit is not established, the old gateway may
still serve, so the CLI keeps its `web.json` and returns the error. Do not
signal a gateway by its bare PID, and do not replace this with a second proof
just before a signal: the PID can still change in between. If the replacement
fails to start, the CLI writes the old options back for the next `albedo web`.
`albedo proxy --stop` and the proxy's `--save` handoff stop a recorded proxy the
same way: the proxy records a secret in `proxy.json` and answers the same
challenge. A detached start that never becomes ready ends its own child through
the child's process handle in
[`startExecutable`](../cli/internal/cli/detached.go), not by PID.

The CLI restarts a CLI login service through its service manager when that
service starts this installation. It leaves a declared service to its owner.
Home Manager restarts its unit when the package changes. The CLI also replaces a
gateway from another build after it restarts the daemon for a build mismatch.
See [`entrypoint`](../cli/internal/entrypoint/lifecycle.go). Package upgrades
restart service gateways with
[`restart-web.sh`](../release/packages/restart-web.sh). Without one of these
actions, a gateway started before an upgrade keeps its old binary. It serves the
new page without the `albedo-gateway` mark, and the page shows the pairing
screen until the user stops that gateway and runs `albedo web`. A gateway from a
release before the ownership check cannot prove itself, so `albedo web --stop`
refuses it and the user ends its process by hand. Read
[Stop a gateway by hand](../docs/web.md#stop-a-gateway-by-hand).

## Paired browser

One web build serves both ways. `albedo web` serves the files for the daemon on
its computer. A static site serves the same files for pairing. The page tells
the two apart at startup in [`mode.ts`](../web/src/lib/mode.ts). The
[gateway](../cli/internal/webui/server.go) adds a meta tag named
`albedo-gateway` to the page it serves. `paired` in `mode.ts` is true when that
tag is absent. A page with `paired` true shows the pairing screen and uses the
iroh transport. The Vite dev server and `vite preview` add the same tag. Run
`npm --prefix web run dev -- --mode site` to work on pairing with no daemon
behind the page. Read `paired` from `mode.ts` when a view must differ. Do not
branch on a build flag. Do not add a second build or a second output.

Run `nix build .#albedo-web` and serve the contents of `result/`. That package
builds on its own, apart from the CLI package (`albedo-client`) and the daemon
package (`albedo-daemon`). To build with npm, run the
[binding build script](../native/iroh/build-web.sh) first. Then run
`npm --prefix web run build`, which writes `web/dist`.
[Vite](../web/vite.config.ts) reads the pairing bindings from
`native/iroh/web-dist` or from the directory in `ALBEDO_IROH_WEB`. Without
bindings and without that variable, the build still serves `albedo web`. A page
from a static site then cannot pair. The bindings load only when a page pairs.

Serve the files at the root of an HTTPS origin. Serve the WebAssembly file as
`application/wasm`. If the site sets a content security policy, allow `https:`
and `wss:` in `connect-src`. Allow `'wasm-unsafe-eval'` in `script-src`. Allow
`blob:` in `img-src` and `media-src` for transcript attachments.

Run `albedo pair` on the daemon's computer to create an invitation link. The CLI
in [`web_pair.go`](../cli/internal/cli/web_pair.go) writes the link as the only
line on stdout and its notes on stderr. It draws a QR code on stderr only when
stdout and stderr are both terminals, so `albedo pair > file` draws none.
`terminalQR` draws the code whatever the window's size, and `albedo web` uses it
too.

The [iroh lifecycle actor](../apps/albedo/src/albedo/lifecycle/iroh.gleam) owns
the pairing addresses. It saves them with the grants in `iroh-grants.json`. The
addresses are the relay and the web address that invitations open. The web
address defaults to `https://app.albedo.sh`. The relay defaults to one the
daemon chooses; see [The automatic relay](#the-automatic-relay). These addresses
do not belong to a [persisted settings](settings.md) group.

`PATCH /server/iroh` changes the addresses for `albedo pair config` and for the
pairing settings form. The request needs `If-Match` with the ETag from the
pairing listing. Each invitation reports the web address in `web_url`, and
clients build the link from that field. Do not keep a second default for either
address, and do not add a client-side setting for one. A relay change restarts
`albedo-iroh` and drops the invitation still waiting.

`albedo pair --url` sends a web address for one invitation in the invitation
request's `web_url`. The daemon checks it with the same rules as a saved
address, below, before it replaces the open invitation, and does not save it.
The CLI refuses only a value that cannot be a link at all, such as a port out of
range. Keep the address policy in the daemon.

Address rules need care in two places:

- The URL parser in `albedo-iroh` reads a host whose last label looks numeric,
  such as `1.2.3.08`, `a.1.`, or `a.0x1`, as an IPv4 address.
  [`plain_host`](../apps/albedo/src/albedo/lifecycle/pairing.gleam) therefore
  accepts such a host only as four decimal octets without leading zeros.
- Only the helper's parser knows every host it refuses, such as a malformed
  internationalized name like `xn--0.example`. Before it saves a relay, the
  daemon runs `albedo-iroh relay <value>` through
  [`iroh_relay`](../apps/albedo/src/albedo/lifecycle/iroh_relay.gleam). The
  helper prints the relay as it would register with it, and the daemon saves
  that spelling. It answers `iroh_relay_refused` when the helper refuses the
  relay and `iroh_unavailable` when the helper is missing.
  [test/iroh-helper.sh](../test/iroh-helper.sh) builds the helper and prints the
  path Cargo wrote it to. `test.sh` and a direct `e2e/run.py` export that path
  as `ALBEDO_IROH_BIN`, and a snapshot launcher keeps it as its default. The
  check runs through `albedo_ports/subprocess`: the helper is killed at a
  5-second deadline counted from launch, however much it writes, and its answer
  is cut at 1 KiB. The handler compares `If-Match` with the current addresses
  before it starts the helper, so a stale change launches nothing. Do not run
  the helper through a port read without a deadline, or a stuck helper keeps
  running after the request ends.
- Browsers disagree on some host names. Firefox checks each `xn--` label as
  IDNA, and Chromium and WebKit do not, so `https://xn--0.example/` opens in two
  of them. A web address is accepted only when the WHATWG URL parser accepts it
  and every `xn--` label is valid IDNA. The daemon asks
  `albedo-iroh web <value>`, whose `url` crate applies both, after
  `pairing.web_address` accepts the value (`iroh_relay.check_web`). This covers
  a saved address and one sent for a single invitation. A refusal answers
  `invalid_request`, and a missing helper answers `iroh_unavailable`. Do not
  judge `xn--` labels with Go's parser or in Gleam; neither applies IDNA.
- Clients compare relays as strings, so each relay has one spelling.
  `pairing.addresses` reads a saved relay, including one saved by an older
  daemon, and `ALBEDO_IROH_RELAY` in the spelling `relay_origin` writes. The
  ready callback stores the helper's reported relay the same way. ETags and the
  restart decision use that value. `pairing.Addresses` also carries
  `default_relay`, the `ALBEDO_IROH_RELAY` a reset goes to, or none when a reset
  measures again, and `source`. A reset onto an environment relay other than the
  built-in relay goes through the same helper check before anything is saved or
  the invitation is cancelled. The listing, the ETag, and the reset check all
  read those fields. A browser that reviewed one reset target therefore cannot
  reset onto another after a restart changed `ALBEDO_IROH_RELAY`. An environment
  relay `relay_origin` refuses stays as written, and the companion's start logs
  it.

Read the user steps in
[Pair a browser on another device](../docs/web.md#pair-a-browser-on-another-device).
[The CLI](../cli/internal/cli/web_pair.go) puts the invitation in a URL
fragment, `#pair=<invitation>`. The pairing settings screen builds the same link
with `encodeInvitation` in [`invitation.ts`](../web/src/lib/invitation.ts). The
invitation is base64url without padding of packed bytes, not JSON, so the link
and its QR code stay short. The bytes are, in order:

- one byte, the format version, `2`;
- 32 bytes, the daemon's endpoint ID;
- 32 bytes, the one-time code, which the daemon spells as 43 base64url
  characters;
- 4 bytes, big-endian, the expiry in Unix seconds, or 0 for none. The daemon
  sends 0 when its clock gives a time past 32 bits (`pairing.wire_expiry`), and
  clients then show no expiry;
- 2 bytes, big-endian, the relay's length, then the relay as UTF-8;
- 1 byte, the computer name's length, 0 for none, then the name.

Nothing follows the name. `read_invitation` in
[`pairing.rs`](../native/iroh/src/pairing.rs) reads the bytes for the
[browser binding](../native/iroh/src/browser.rs). It refuses another version,
missing or extra bytes, an endpoint ID that is not a valid key, a relay that is
not an HTTPS origin, and a name that is not 1 to 32 ASCII letters, digits, and
hyphens. Both writers refuse fields the layout cannot hold, such as a code that
is not the canonical spelling of 32 bytes. They also refuse, as a `relay`
problem, an invitation longer than the reader's 4,096 characters, since only a
long relay reaches that length. The writers and the reader all test against
[`pairing-invitations.json`](../test/fixtures/pairing-invitations.json), so
change all three and the fixture together. The `albedo-iroh` Nix package lists
the fixture in its sources, because its check runs the reader's tests.
[Startup](../web/src/main.ts) removes the fragment before it loads the pairing
screen. An invitation opened in the same tab during an attempt waits for that
attempt to finish before it shows its own review screen.
[`invitation.ts`](../web/src/lib/invitation.ts) parses the link on the web side.
It refuses text longer than a page address, `#pair=`, and a 4,096-byte
invitation before it trims or parses it, and it refuses an invitation past the
4,096-byte limit of the bindings. A refused invitation opens the invalid-link
screen, and an oversized fragment still leaves the address. The paste control
checks the length before it trims the text too, so oversized text can be
submitted and opens that screen. It also holds the one invitation a stale-build
reload puts back in the address. The pairing screen replaces it when another
invitation supersedes it and clears it when the user cancels, when pairing
succeeds, and when the computer refuses the invitation for good. Do not keep a
second copy for the reload.

[`Pairing.svelte`](../web/src/lib/Pairing.svelte) keeps two values apart. The
invitation supplies a display name. The
[iroh binding](../native/iroh/src/browser.rs) authenticates the endpoint. The
CLI and the browser show the first 12 hex digits of the endpoint ID in three
groups of four. The user compares those digits by eye. The binding uses the full
endpoint key, and the daemon decides whether an invitation has expired. If a
long relay address or web address makes the link too long for the QR encoder,
the user opens the printed link instead.

The pairing settings show a QR code of the invitation link under the link, so a
phone can scan it from the screen. `qrCode` in [`qr.ts`](../web/src/lib/qr.ts)
draws it as an SVG path with [uqr](https://github.com/unjs/uqr), in byte mode at
error correction level M, with the four-module quiet zone the standard requires.
Level M survives glare and moiré on a screen. The CLI uses level L, because a
terminal has less room. The browser draws the code because the link carries the
invitation's secret. Do not send the link to a service, an image address, or a
log to draw it. The settings load `qr.ts` only when they show an invitation, so
the encoder stays out of the first load. A failed load reloads the page once for
a stale build, as [`startup.ts`](../web/src/lib/startup.ts) describes, and
otherwise leaves the link without a code. A link longer than level M holds,
2,331 bytes, also gets no code. A code shows only beside the link it was drawn
from, so it goes when the invitation is used, expires, or is replaced. It is
dark on a white tile in both themes, because many scanners miss an inverted
code. Its corners stay square, so the quiet zone stays whole. Its text
alternative names it without the link. Keep the copyable link beside it, because
a QR code is no use on the same device.

[`pairing.svelte.ts`](../web/src/lib/settings/pairing.svelte.ts) owns the
requests and screen states of the pairing settings. In a paired browser, turning
pairing off ends the connection the page talks through. The store sends nothing
on that connection after it, and shows the off state without reading the
listing.

A relay move from a paired browser follows the staged move described under the
helper's retirement above. The store saves an edited web address on its own
first, then prepares the move. It keeps the move beside the saved relay with
`stageSignerRelay` in [`pairing-key.ts`](../web/src/lib/pairing-key.ts), so a
reconnect can still find the computer if an answer is lost. `proveRelay` in
[`iroh-transport.ts`](../web/src/lib/iroh-transport.ts) opens a second
connection through the new relay with the saved key, beside the one in use.
`settleMove` confirms over it and saves the new relay with `settleSignerRelay`
only once the computer says it is in effect, and the transport then adopts that
connection and closes the old one. Only a confirmation answered with status 200
commits, and its body is never read, so a body that stalls cannot hide the move.
A refusal code decides the outcome without another request. Any other answer, or
none, reads the listing once over the same connection. When no answer settles
the move, the transport keeps it: it rechecks over the connection in use, and a
reconnect that fails through the saved relay tries the staged one and confirms
there. The binding opens a new endpoint for each connection, so the second
connection needs no binding change, and the one-tab lock still holds: both
connections belong to the tab that holds it.

The screen shows the move's step, then whether the relay moved. A move that did
not happen names why: the computer or the browser could not reach the relay, the
move was not confirmed in time, or the connection dropped before it started. In
each of those the old relay stays in use. The connection-lost state appears only
when the outcome is truly unknown. The fields are disabled while a change runs,
and a failed change leaves what was typed. The wait ends when the screen closes,
and a closed screen asks the daemon for nothing more, but a move already
confirmed is still saved. A new invitation clears the previous link as soon as
the daemon issues it, even if the new link cannot be shown. Each listing read
takes a number, and starting a change makes every read in flight stale, so an
older read cannot erase a new invitation.
[`pairing-settings.test.mjs`](../web/scripts/pairing-settings.test.mjs) checks
the requests and the screen state of each case.

A paired app's name may hold at most 80 UTF-8 bytes once trimmed. `trimName` in
[`pairing-addresses.ts`](../web/src/lib/settings/pairing-addresses.ts) trims as
the daemon's Erlang `string:trim` does, which differs from `String.trim`: it
keeps a no-break space and removes the bidirectional marks. The form measures
and sends that trimmed name, so it never blocks a name the daemon takes or
passes one it refuses.
[`pairing-browser-names.json`](../test/fixtures/pairing-browser-names.json)
holds the boundary cases, and the web test and the daemon's name test both read
it. Change the two rules together.

Pairing screens use one set of words. Keep it that way in
[`Pairing.svelte`](../web/src/lib/Pairing.svelte), in
[`PairingSettings.svelte`](../web/src/lib/settings/PairingSettings.svelte), and
in [`web_pair.go`](../cli/internal/cli/web_pair.go). The daemon's computer is
"your computer" or the name from the invitation. Its endpoint prefix is the
"computer ID". A grant reads as a "paired app". Revoking one reads as "remove".
Turning pairing off reads as "disable", and the off state reads as "pairing is
off". Say what each action does to the browser and to the list on the computer.
Keep the words daemon, endpoint, and grant out of these screens. Quote button
labels as the files write them. The labels include **create invitation**, **pair
this browser**, **open albedo**, and **forget this pairing**.

The browser stores a non-extractable Web Crypto Ed25519 key in IndexedDB on the
website's origin. Web Storage holds the public key ID and the pending pairing
data. A new pairing shows the authenticated computer ID and an **open albedo**
button before it starts the client. The same browser profile can reopen the
website without a new invitation. One tab per paired browser holds the
connection at a time. A second tab waits for the first tab to close and then
connects on its own.

The workspace must not load before the tab holds the connection. Its boards read
browser storage when their module loads and save changes after 250 ms, so a tab
that loaded them while it waited would later save an old board over the first
tab's work. [`main.ts`](../web/src/main.ts) therefore resolves the route from
the page first and then imports only that route's component: the pairing gate on
a paired page, `Popout` and `popouts.svelte` for a `?pop=` address, or `App`.
[`PairedApp.svelte`](../web/src/PairedApp.svelte) imports `App` only when the
gate shows the workspace. Do not import a module that reaches the boards from
startup or from the pairing gate.

Startup must end in a screen when one of those imports fails.
[`startup.ts`](../web/src/lib/startup.ts) owns the rule. Built files have hashed
names, and a newer build removes the old ones, so the first failure reloads the
tab once. The reload puts the open invitation back in the address. A guard in
session storage names the stage that reloaded, and only a stage that loads
clears its own guard. The gate never clears the workspace's guard, so a
workspace file that stays missing reloads once and then shows the startup error
instead of reloading every time the gate comes back. A failure in code the
started page loads later counts as the workspace's. After the one reload a
failed import shows the startup error, whose **try again** button reloads. The
error screen and the workspace's loading line use only the styles in
[`index.html`](../web/index.html), because the app's own stylesheet may be what
failed. The optional input trace never stops startup.

A page restored from the back-forward cache gave up the connection when it was
hidden, so a page that showed the workspace reloads instead of reconnecting. If
the gate cannot read site storage, it shows its own screen before any other, an
invitation's review included. It keeps the invitation in memory and opens it
when the user tries again. A link opened while that screen shows leaves the
address at once and replaces the invitation held in memory. Nothing opens it
until a retry can read storage.

Browser popout windows stay off in a paired browser. Clearing site data removes
the pairing. Pairing again with a new invitation replaces the saved key. The
website's origin must be one you trust. It serves the code that can use the key,
and it displays daemon data.

[`iroh-transport.ts`](../web/src/lib/iroh-transport.ts) uses the WebAssembly
bindings for daemon requests and for event and terminal sockets. Each exchange
uses its own bidirectional QUIC stream. `albedo-iroh` serves at most 32 short
requests of one connection at a time, and up to eight more wait unaccepted. A
further request waits in the browser until a stream finishes. Do not reset a
stream for being over that budget: the page caches a failed artifact file as
missing. Sockets and event streams hold their stream until it closes, so they
have a separate budget of 16 per connection: the event socket and fifteen
terminals. A long-lived stream past it gets a 503 problem with code
`iroh_streams_busy` at once, because waiting would hold a short request's
handler. Do not let long-lived streams share the short budget: one event socket
and 31 terminals would leave every short request waiting. The
[transport test](../native/iroh/src/transport_test.rs) runs the serving loop
over a local iroh connection against a stand-in daemon. The binding reports a
closed connection to the transport, and the transport reconnects. It does not
resend a failed API operation. A session follow resumes from its last handled
cursor, and the session list refreshes when its follow returns. A clear grant
denial stops retries, and so does a missing signing key. The user pairs again
with a new invitation. See [`transport.ts`](../web/src/lib/transport.ts) for the
shared request layer.

Before a peer proves a grant, `albedo-iroh` admits at most eight connections at
once, each within five seconds of getting its slot. Up to eight more arrivals
wait in arrival order for up to six seconds, and each gets its own five seconds
once admitted. A refused peer gets one more second to read its refusal, but its
slot is free again before that second starts, so the line's arithmetic holds. A
further arrival is refused at once. Slow strangers therefore cannot refuse a
paired browser's reconnect, though sustained contention can still delay it by a
few retries of the browser's backoff.

The [wire module](../native/iroh/src/lib.rs) owns the message format. It defines
length-prefixed JSON headers and length-prefixed text or binary socket messages.
HTTP body bytes stream right after the headers.
[`upstream.rs`](../native/iroh/src/upstream.rs) allows ten seconds between
chunks from a request body. After the upload it gives the daemon sixty seconds
to send response headers. It reports the two timeouts as two different HTTP
problems.

Paired responses cross the relay compressed. `IrohClient::request` in the
[bindings](../native/iroh/src/browser.rs) adds `accept-encoding: zstd` unless
the request names its own `accept-encoding` or the daemon could answer it with
an event stream. The daemon streams only when `Accept` gives `text/event-stream`
a quality above zero, by name, through `text/*`, or through `*/*`. The bindings
read `Accept` with the daemon's rules in
[`accept.gleam`](../packages/albedo_web/src/albedo_web/accept.gleam). They do
not ask when any `Accept` field could select an event stream or when the daemon
would refuse the field. A request with no `Accept` asks for zstd, because the
page names `text/event-stream` on every event stream it opens. `albedo-iroh`
forwards `accept-encoding` to the daemon and `content-encoding` back. Neither
header is changed on the way. The daemon then compresses JSON and text replies
as described in
[encoding rules](../docs/http-api-design.md#encoding-limits-and-pagination). The
bindings read every `content-encoding` field of a reply, in order, as one list.
When that list is zstd alone, they decode the body in
[`coding.rs`](../native/iroh/src/browser/coding.rs) and report the reply without
`content-encoding` and without `content-length`. Any other list leaves the body
and its headers as they arrived, as `fetch` does with a coding it cannot decode.
Page code therefore sees the decoded body, as it would from `fetch`. No browser
decodes zstd through `DecompressionStream`, so the decoder ships in the
bindings. It is the pure-Rust `ruzstd` crate, and only the WebAssembly build and
the helper's tests compile it. `IrohRequest` reads every body through `Body` in
`coding.rs`. The helper's
[transport tests](../native/iroh/src/transport_test.rs) read a real companion's
replies through that same reader. After a cancel, a read returns nothing more,
even when the decoder already holds whole blocks. The reader drops its decoder
as soon as the body ends, fails, or is canceled. It pauses on a zero-delay timer
every 256 decoding steps or 1 MiB of output, counted across reads, so the
browser can handle input and paint during a long run of blocks.

The decoder takes one block at a time. The format caps a block's output at 128
KiB, but `ruzstd` checks that cap only while it runs a block's sequences. A
malformed block can still decode to about 1.1 MiB: up to 1 MiB of literals from
its 20-bit size field, plus 128 KiB of sequence output. The decoder also holds
back the frame's window until the frame ends. One read therefore holds at most
the window, one block of input, and one block's output, about 9.3 MiB under the
8 MiB window cap. It discards a skippable frame as its bytes arrive, so a large
one costs no memory. It refuses a frame whose window is larger than 8 MiB, the
same cap the [CLI](../cli/internal/daemon/coding.go) uses. The daemon's frames
declare at most 64 KiB. The decoder checks a frame's checksum and declared
content size when the frame has them. A coded body must hold at least one frame,
though that frame may decode to nothing. A corrupt, truncated, or refused body
fails only that request, with an `IrohTransportError`. `ruzstd` holds back the
newest window of a frame until the frame ends. A flushed event would therefore
wait for later output, so a request that could get an event stream is asked for
as identity. Paired pages follow sessions over the event socket and never fall
back to an event stream today. Do not ask for zstd on a stream that must deliver
each chunk as it arrives. Request bodies and socket messages are not compressed.

A paired browser and the page from `albedo web` show the same views. The daemon
checks the browser's grant in
[`http_iroh.gleam`](../apps/albedo/src/albedo/http/http_iroh.gleam) and then
handles the request as it handles one from the gateway. A paired browser can
therefore call every route the gateway page can call. It can change settings,
connect provider accounts, change extension settings, and manage pairing. Under
`/server/iroh`, `paired_route` admits the pairing management operations and
refuses the callbacks that belong to `albedo-iroh`. Unknown shapes under
`/server/iroh` also get a refusal. The HTTP layer passes the paired caller, its
signing key and the helper's credential, on to the iroh actor with each
management operation. The actor checks both again against its current state
before it applies the operation. A revoke or a disable can reach the actor
between the two checks, so do not pass a bare flag that says the caller was
admitted.

The actor saves the grants file synchronously, so a call to it can wait. HTTP
ingress therefore refuses a missing or wrong helper credential before any actor
call. The actor publishes digests of the running helper's credential and of a
retiring helper's credential through
[`albedo_process/pinned`](../packages/albedo_process/src/albedo_process/pinned.gleam),
keyed by the daemon home. It replaces them when a helper starts or retires and
clears them when the helper stops and when the actor restarts. `http_iroh`
checks the callbacks and forwarded requests against them. The actor still checks
every call itself, so keep its check.

Turning pairing off from a paired browser stops the helper that carries that
browser's own connection. The helper forwards each request with
`x-albedo-iroh-stream`, which names its stream. The actor retires the helper
instead of closing it. Its credential stops authenticating at once, and before
the actor answers it writes `retire <stream>` to the helper's standard input.
The signal does not ride on the answer, so it holds whether the operation
answers success or a problem. In
[`companion.rs`](../native/iroh/src/companion.rs) the helper then refuses new
connections and streams, closes every other connection, and cancels every other
stream on the requesting connection, open terminals and event sockets included.
It stops the membership checks too, because the retired credential would fail
them and close the connection early. It gives the named answer two seconds from
the signal, headers and body together, for the browser's transport to
acknowledge every byte. It then calls `POST /server/iroh/delivered/{stream}`.
The signal and the answer reach the helper on separate channels, in either
order, so the signal can land after the stream finished or as its exchange ends.
Exactly one side confirms: the stream, when it ends and finds itself retired, or
the command, when the stream is already gone. Both decide under the lock on the
helper's stream table, so keep that check after the exchange ends rather than
only inside the serving loop. The actor accepts only the retiring credential and
that stream. It closes the helper on that call, when the helper exits, after
five seconds, when the app that asked is removed, or on a local disable. Do not
move the reply ahead of the close instead: the close discards bytes still in
flight. Local callers keep the immediate close.

A paired browser moves the relay in stages, and the "Relay moves" section of the
[iroh actor](../apps/albedo/src/albedo/lifecycle/iroh.gleam) states the
invariants. `POST /server/iroh/moves` prepares: the actor writes
`move <tag> <relay>` to the helper, which brings up a second endpoint with the
same key beside the one in use and writes `online <tag>` or `offline <tag>` on
its standard output. The actor then answers 202 with a one-time `move` token.
The browser connects through the new relay with its key and confirms with
`POST /server/iroh/moves/{move}` over that connection. The helper names each
forwarded connection's relay in `x-albedo-iroh-relay`, and the actor accepts the
confirmation only from the browser that asked, through the new relay. It then
saves the relay and writes `commit <tag>`, and the helper closes the old
endpoint. Any other end writes `abort <tag>` and keeps the old relay. A paired
browser's plain `PATCH /server/iroh` that would move the relay gets 409
`iroh_move_required`. Do not save anything before the confirmation: a lost
answer or an unreachable relay must leave the browser a way back. After a lost
answer, the settings form drops an address edit only when the listing read on
reconnect shows the value that change sent, which for a reset is the relay the
computer measured
([`settledEdits`](../web/src/lib/settings/pairing-addresses.ts)). An edit the
change never sent stays as typed, even when the ETag changed. Do not add a route
allowlist for a paired browser. Do not hide a view in a paired browser to limit
what it can do. A paired app can already run commands as the daemon's user, so
such a limit protects nothing.

Event and terminal attachments use WebSockets on both transports.
[`routes.rs`](../native/iroh/src/routes.rs) checks each path before
`albedo-iroh` forwards it. Route separators and dot segments then mean the same
thing at both hops.

Transcript attachments in a paired browser load through iroh and stay in the
page as object URLs. An attachment on screen that failed to load can retry after
a reconnect.

Artifact previews work in a paired browser. The design lives in
[Artifacts](artifacts.md#serving-and-isolation). In short, the app frames the
static document `/artifact-frame/` with a `sandbox` attribute, and the site
sends a sandbox `Content-Security-Policy` for that path. The framed document
gets an origin of its own. The app then answers that document's requests for the
artifact's files over the paired connection through a message port. The **open
in a browser tab** action does not appear in a paired browser.

Provider sign-in works in a paired browser. A device-code sign-in needs no
change. A sign-in that redirects to the daemon's loopback address cannot finish
on another device, because that browser cannot reach the daemon's computer by
loopback. [`SignIn.svelte`](../web/src/lib/settings/SignIn.svelte) and
[`SignInRow.svelte`](../web/src/lib/settings/SignInRow.svelte) therefore show
the paste box by default when `paired` is true. The user pastes the code, or the
address the provider's page ended on. Read [authentication](auth.md) for the
sign-in flows.

### The automatic relay

[`pairing`](../apps/albedo/src/albedo/lifecycle/pairing.gleam) owns the relay
order and the candidates. The relay in effect is the saved one, else
`ALBEDO_IROH_RELAY`, else `automatic_relay` in the grants, else
`pairing.default_relay` (US East). `pairing.candidate_relays` lists n0's four
public relays. n0 runs and rate-limits them; user docs point people who need
more to their own relay. The listing and every address reply name the source in
`relay_source`: `saved`, `environment`, `automatic`, or `unchosen`.

The choice is measured only in two cases. `pairing.measures` holds when pairing
is off, nothing is saved or set, no choice is saved, and no app is paired; the
invitation that turns pairing on then measures. A relay reset with no
`ALBEDO_IROH_RELAY` measures again and reaches the actor as
`pairing.Remeasured`. The listing reports `pairing.measures` as
`measures_relay`. Clients read it to say whether the next invitation measures,
and do not infer that from `relay_source` or `enabled`: a home paused with an
app paired is `unchosen` but does not measure. Both run
[`iroh_relay.nearest`](../apps/albedo/src/albedo/lifecycle/iroh_relay.gleam),
which runs `albedo-iroh nearest <candidates>` with an 8-second deadline
(`iroh_relay.nearest_ms`). The helper's
[`nearest`](../native/iroh/src/nearest.rs) starts one throwaway endpoint per
candidate at once and names the first whose relay connection is up, so the
answer is a relay that works, does not depend on the argument order, and leaves
out a candidate that never connects. Its whole run, binding included, takes at
most six seconds, and closing the endpoints at most one more. The actor never
waits for the network. It decides again with `pairing.enable` or
`pairing.configure` against its current state, so a measurement that raced
another change is ignored or refused by the ETag.

The pairing actor owns the first invitation's measurement, as "The first
invitation" in [`iroh.gleam`](../apps/albedo/src/albedo/lifecycle/iroh.gleam)
describes. It records the measurement before it starts it in a process of its
own, so a disable cancels the waiting invitation even with pairing still off,
and a second first invitation shares the measurement instead of starting
another. Do not measure for an invitation in the HTTP handler: the actor would
not know an invitation is pending, and a disable during the measurement would be
undone. A reset still measures in the request, because the actor compares its
ETag when it applies the change.

One deadline covers an invitation, counted from the request's arrival:
`iroh.invitation_ms` adds the web address check (5 seconds), the measurement (8
seconds), a second for the save, and the helper's start (18 seconds). Each stage
has its own limit in `iroh.Timing`, so a request whose stages each finish in
time is issued. Pairing turns on only while the whole helper start still fits,
so an invitation that fails for time saves nothing. The daemon answers within 33
seconds, and the CLI waits 35 (`invitationTimeout` in
[`iroh.go`](../cli/internal/daemon/iroh.go)). Raising a stage's limit raises
both.

A failed measurement saves the built-in relay. Only a candidate is ever saved.
The choice never changes on its own: a paired browser reaches the helper only
through the relay it paired with. Do not measure at boot, on a timer, or after a
network change. A version 1 grants file without `automatic_relay`, written
before the automatic choice, reads as the US East relay, so existing pairings
keep working. The encoder writes version 2, which always carries the field, as
null before a choice. Daemons before the choice read only version 1 and would
ignore the field, so they refuse the newer file rather than move the relay.

A reset from the computer is a relay change like any other when the measured
relay differs: the helper restarts and the open invitation is cancelled. A reset
from a paired browser goes through the staged move with the measured relay, and
a plain `PATCH` from it that would move is refused with `iroh_move_required`.
`default_relay` appears in the listing only when `ALBEDO_IROH_RELAY` is set. The
settings form shows `closest public relay` as the cleared field's placeholder
without it, and warns that the relay is measured again rather than that it
moves.

### Deploy the static site

The repository builds a container image of the site from
[`web/Containerfile`](../web/Containerfile). Build it from the repository root.

```sh
podman build -f web/Containerfile -t albedo-web .
podman run --rm -p 8080:8080 albedo-web
```

The image builds the pairing bindings and then builds the client with them.
Caddy serves the files on port 8080 as an unprivileged user. Put TLS in front of
the container. [`caddyfile.mjs`](../web/scripts/caddyfile.mjs) writes the Caddy
configuration from the build's `_headers` file. The image therefore sends the
policy that matches its page. Change headers in
[`site-policy.mjs`](../web/scripts/site-policy.mjs). Do not edit the generated
Caddy configuration. The image holds no state and runs no daemon.

You can also publish the `albedo-web` package output, or the npm build in
`web/dist`, on a dedicated HTTPS origin. The [build](../web/package.json) writes
`_headers` in the form Cloudflare Pages and Netlify read. On another static
host, turn those lines into response headers before you publish. Send the policy
on the document and on any fallback that serves the document. The built HTML
carries a second copy of the content directives for a host that ignores
`_headers`. That copy must also allow what `albedo web` needs, so it permits
blob workers that the header policy forbids. Both copies allow same-origin
frames with `frame-src 'self'`. That directive limits what the document may
frame. `frame-ancestors` limits who may frame the document, and only a response
header can carry it. `albedo web` sends its own stricter header as well. Only a
response header can stop another site from framing the document. Without one,
another site can frame the pairing screen and trick a user into clicking through
it. Each host must send `frame-ancestors 'none'` and `X-Frame-Options: DENY` on
the document.

One document needs its own rule. The artifact document lives at the folder
address `/artifact-frame/`, from `artifact-frame/index.html`. It must drop the
site-wide policy and send the sandbox policy instead, with
`frame-ancestors 'self'`. In `dist/_headers` the `! Header` lines do that drop,
for `/artifact-frame/` and for `/artifact-frame/index.html`. Cloudflare Pages
reads that form, and the Caddy image above honors it through `caddyfile.mjs`.

A host matches a header rule against the address it finally serves. Cloudflare
Pages moves `/name.html` to `/name` and `/name/index.html` to `/name/` before it
applies `_headers`. Caddy serves `/artifact-frame/index.html` as named. Both
move `/artifact-frame` to `/artifact-frame/`. The folder address is therefore
final on both, and the rule names it. Do not move the document back to a file
address such as `/artifact-frame.html`. On Cloudflare Pages that address ends on
`/artifact-frame`, which gets only the site-wide rule, and every preview stays
blank.

Hosts that do not honor this rule fail in two ways:

- A host that sends the site-wide rule but ignores the document's exception
  sends `frame-ancestors 'none'` and `X-Frame-Options: DENY` on the document.
  The browser refuses to frame it, so artifact previews stay blocked. Pairing
  and the workspace still work.
- A host that ignores all of `_headers` sends neither rule. Artifact previews
  work, because the app's `sandbox` attribute gives the document an origin of
  its own. The app loses its response-level protection against framing by
  another site, as described above.

Serve JavaScript, WebAssembly, and CSS with their declared MIME types.
Revalidate the document. Cache the content-hashed assets as immutable. Keep the
matching assets available when you switch the document to a new release.

Deploy only the build's files to that origin. Keep uploads, user HTML, preview
apps, and reverse proxies on other origins. Keep analytics and tag-manager
scripts off the origin as well. The script policy trusts files on the app's
origin and the exact inline bootstrap in the built document. It allows
WebAssembly compilation and blocks general JavaScript evaluation. `connect-src`
allows any HTTPS or WSS host. Each daemon chooses its relay, and the invitation
names that relay, so one site serves every relay. A script running on this
origin could therefore send page data to any host. The script policy is the only
control that stops it. Do not loosen `script-src`. Test pairing against the
headers you deploy.

[`markdown.ts`](../web/src/lib/markdown.ts) renders raw tags as text. It filters
links and turns remote images into links. A paired browser fetches daemon
attachments through iroh and shows them as image or media object URLs. Keep API
routes off the static site. Keep frame routes off it too, apart from the static
`/artifact-frame/` document. The site operator controls the JavaScript that can
use the origin's signing key and read daemon data. Response headers do not
protect against a compromised build or a compromised origin.

### Browser authentication

[`pairing-key.ts`](../web/src/lib/pairing-key.ts) stores the private signing key
as a non-extractable `CryptoKey`. IndexedDB structured cloning carries the key.
Pairing writes the key and a pending marker before it contacts the daemon. If
the daemon saves the grant and the browser loses the reply, the browser can
prove it holds the pending key and finish saving the pairing.

The [browser binding](../native/iroh/src/browser.rs) uses a fresh iroh transport
key for each connection, so no TLS session is ever resumed and no proof can ride
in early data. Once the QUIC handshake finishes, the browser sends one message
on the first stream: the typed request and its signature. `albedo-iroh` answers
with the grant, so signing in takes one round trip after the handshake. Both
ends build the proof text from the v2 domain label, the authenticated daemon
endpoint ID, 32 bytes of TLS exporter keying material, and the typed request.
The exporter value depends on both ends' random values and key shares, so a
proof recorded on one connection fails on any other, also after `albedo-iroh`
restarts. The request carries the public signing key. It also tells pairing
apart from reconnect, and pairing carries the invitation code and name.
`albedo-iroh` checks the proof before it redeems an invitation or admits an
application stream. It looks up grants by public signing key, and revocation
uses that key too. The contract and its tests live in
[`lib.rs`](../native/iroh/src/lib.rs). Do not drop the TLS binding from the
proof text: with no challenge from `albedo-iroh`, it is the only thing that
makes a proof fresh.

The protocol version is the QUIC ALPN, `albedo/web/2`. `albedo-iroh` accepts
only its own version, so a page and a helper from different builds fail the TLS
handshake. They never exchange admission messages, so a misread can never end in
a refusal that makes the page forget its key. The binding reports that failure
as `IrohProtocolMismatch`. [`reloadForProtocol`](../web/src/lib/startup.ts) then
reloads the page once to load the build the site serves now, keeping an open
invitation. Its session guard holds until a connection is admitted, so a page
whose computer runs another build retries on the usual backoff instead of
reloading again. The helper refuses any ALPN but its own, so the page sees the
refusal whichever side is newer. Give any change to the admission stream or the
streams after it a new ALPN. A page built before the version existed cannot
recognize the failure and retries until it is reloaded.

#### Versions of the page and the daemon

The static site and the daemon update separately, so a paired page warns about a
difference and never blocks on one. Two checks run.

- Sign-in protocol. After a declined reload, the transport reports the link
  state `other-version` in place of `offline` and keeps retrying. It holds that
  state through each retry, without a `connecting` step between, until a
  connection succeeds or another kind of failure replaces it. The gate shows the
  explanation for it in place of the offline screen, and `pair()` shows it as
  the problem when an invitation meets another protocol.
- API contract. The page carries the contract digest in
  [`api-digest.gen.ts`](../web/src/lib/api-digest.gen.ts), which
  [apigen](../cli/tools/apigen/main.go) writes with the Go and Gleam digests
  from `docs/openapi.yaml`. Two seconds after each connection, `Pairing.svelte`
  reads `api_digest` from `GET /server` once, so the read never competes with
  the workspace's first requests. A reconnect reads it again, since the computer
  may have been updated while the tab stayed open. A daemon that predates the
  field counts as different. A failed read shows nothing.

[`versions.ts`](../web/src/lib/versions.ts) decides what to show from the link
state, both digests, and the pair the browser last dismissed. A dismissal is
kept in local storage for that pair of digests only, so another page build or
another daemon shows the notice again. A digest has no order, and nothing else
`GET /server` reports orders two builds: `protocol` is a constant and `build` is
a path label. The copy therefore names both actions, reload the page and update
Albedo on the computer, instead of guessing which side is older. Do not compare
`build` or capability numbers to guess.

The check runs only on a paired page. Under `albedo web`, the gateway's own
`CheckAPI` refuses a daemon with another digest, so a difference there can only
come from a tab older than the gateway. The gateway page has no reconnect signal
to recheck on, and this check does not add one.

Tests: [`versions.test.mjs`](../web/scripts/versions.test.mjs) models the
decision over connections, refusals, dismissals, and page builds;
[`iroh-transport.test.mjs`](../web/scripts/iroh-transport.test.mjs) covers the
`other-version` state; and the
[paired startup probe](../test/manual/paired-startup/probe.mjs) drives both
states in a browser through its fake bindings.

The daemon makes its pairing decisions in pure functions in
[`pairing.gleam`](../apps/albedo/src/albedo/lifecycle/pairing.gleam). The
decisions cover redeeming, revoking, renaming, turning pairing off, recording a
connection, changing the addresses, and admitting a forwarded request. Each
function takes the grants, the invitation still waiting, and the clock readings
as values. The iroh actor reads the clocks, calls the functions, saves what they
return, and restarts `albedo-iroh` when a result asks for it. One invitation
admits one signer. The same signer can redeem it again with no change. A
different signer with the live code gets 403 `iroh_invitation_used`. Every other
refusal gets 403 `iroh_invitation_forbidden`, and the daemon checks the code
first.
[`iroh_grants.gleam`](../apps/albedo/src/albedo/storage/iroh_grants.gleam) owns
the file format for the saved grants.

Test these decisions with property and model tests in `gleam test`. Do not add
end-to-end scenarios for them.

- [`pairing_model_test`](../apps/albedo/test/albedo/lifecycle/pairing_model_test.gleam)
  replays generated pairing histories against a model. It includes wall-clock
  jumps and checks each grant's pairing and last-connected times.
- [`pairing_configure_test`](../apps/albedo/test/albedo/lifecycle/pairing_configure_test.gleam)
  covers address changes, ETags, and restarts of `albedo-iroh`.
- [`iroh_routes_test`](../apps/albedo/test/albedo/http/iroh_routes_test.gleam)
  checks that a paired app reaches pairing management and never reaches the
  callbacks for `albedo-iroh`. Change this test together with `paired_route`.
- [`iroh_addresses_test`](../apps/albedo/test/albedo/http/iroh_addresses_test.gleam)
  fuzzes relay, web address, host, and name checks. It also checks that an
  invitation's web address is refused before the pairing actor is asked, and
  that the handler measures the relays exactly when a choice is due.
- The `pairing_addresses` contract
  ([pairing_addresses_test.py](../test/contract/pairing_addresses_test.py))
  checks that the CLI builds a link from every web address the daemon accepts,
  and that the helper reads every accepted relay and every candidate relay in
  the daemon's spelling.
- [`iroh_grants_test`](../apps/albedo/test/albedo/storage/iroh_grants_test.gleam)
  checks the `iroh-grants.json` codec.
- [`iroh_actor_test`](../apps/albedo/test/albedo/lifecycle/iroh_actor_test.gleam)
  drives the actor with a stand-in for `albedo-iroh`. It covers what the pure
  decisions cannot see, such as a paired operation that arrives after a revoke.

Copying Web Storage or JSON data cannot copy the private key. Code that runs on
the origin can still ask Web Crypto to sign. Access to the browser profile and
to the OS account counts as part of the trust boundary. A privileged browser
extension does too, and so does the integrity of the website that serves the
client. Pairing needs Web Locks, IndexedDB, and Web Crypto Ed25519 on a secure
origin.

The [paired startup probe](../test/manual/paired-startup/probe.mjs) builds the
client with a fake pairing binding and drives headless Chrome with real site
storage and Web Locks. It checks that a waiting tab writes no board keys and
keeps the first tab's saved boards when it takes over. It checks the blocked
storage screen, a link opened while storage is blocked, and which invitation a
stale-build reload carries. It serves the same build as `albedo web` does too,
and checks that a workspace file that stays missing reloads once and then shows
the startup error on either kind of page, that **try again** recovers once the
file is back, and that a missing popout file leaves the ordinary page alone. Run
it from the repository root in the Nix development shell with
`CHROME=$(command -v chrome-headless-shell)`. It needs no daemon and no network.

[`qr.test.mjs`](../web/scripts/qr.test.mjs) checks what `qrCode` draws for
generated pairing links against the standard: the smallest symbol size for the
link at level M, the quiet zone, the finder and timing patterns, and valid
format information. No QR decoder is among the web dependencies, so the
[QR probe](../test/manual/iroh-pairing/qr.mjs) decodes the code with `zbarimg`.
It creates invitations in the gateway's pairing settings at desktop and phone
width, in the light and dark themes. It checks that each code reads back as the
link beside it, is dark on a light tile with its quiet zone, and fits the
settings without sideways scrolling. It checks that disabling pairing removes
the code. It also decodes codes the built encoder draws for 40 generated links.
Run it through the pairing probe's script, which owns the private daemon, with
the same variables as below. It takes `zbarimg` from `PATH` or `ZBARIMG`, or
else builds zbar from the flake's nixpkgs. It keeps its screenshots in
`ALBEDO_PAIRING_EVIDENCE`.

```sh
test/manual/iroh-pairing/run.sh test/manual/iroh-pairing/qr.mjs
```

The [pairing probe](../test/manual/iroh-pairing/run.sh) is the only test that
pairs a real browser. It starts a private snapshot daemon and a signed-in
`albedo web` gateway. It serves `web/dist` as a static site with the headers
from `web/dist/_headers`. [`probe.mjs`](../test/manual/iroh-pairing/probe.mjs)
then drives the gateway's pairing settings and the static site in headless
Chrome over the real relay. The probe checks the paste box and recovery after an
interrupted promotion. It checks that a second browser gets a refusal for a used
invitation. It checks that copied Web Storage fails and that a bad proof fails.
It checks the non-extractable key. It also checks rename, disable and re-enable,
reconnect after a browser restart and after a daemon restart, pairing again
while paired, and removal. After removal the browser must forget its key, and
its old invitation must fail. From the paired page's own settings, the probe
moves the relay and back, and it turns pairing off. The page must get each
answer, follow the relay, and reconnect once the computer turns pairing back on.
The first invitation measures n0's four public relays for real, and the moves
use the other three, so the probe works whichever relay this machine reaches
first. Each relay reset measures through a stand-in for `albedo-iroh nearest`
that answers a relay other than the one a restored choice would give. Run the
probe from the repository root in the Nix development shell.

```sh
ALBEDO_CLI=/path/to/albedo ALBEDO_DAEMON=/path/to/albedo-daemon \
  ALBEDO_IROH_BIN="$(test/iroh-helper.sh)" \
  test/manual/iroh-pairing/run.sh
```

`ALBEDO_DAEMON` names a launcher from `test/snapshot-daemon.sh`. Build
`web/dist` first. The development shell supplies `playwright-core` through
`PLAYWRIGHT_MODULE` and supplies the `chrome-headless-shell` the probe drives.
Set `ALBEDO_BUILD` to the same label for the CLI and the daemon to avoid
build-mismatch notices. The script stops the daemon, the gateway, and
`albedo-iroh` on exit. It keeps screenshots in `ALBEDO_PAIRING_EVIDENCE`.

## Gateway lifecycle

`albedo web install` installs a login service on Linux or on macOS. It then
waits for the gateway to listen. The default service uses loopback on port 4317.
The install command accepts `--bind-url`, `--port`, repeatable `--allow`, and
the `--no-auth` override. See
[`web_options.go`](../cli/internal/cli/web_options.go) and
[`web_background.go`](../cli/internal/cli/web_background.go).

Refreshing an active service restarts it in five cases. The restart happens when
the bind URL changes, when the port changes, when the network selection or auth
override changes, when the running gateway comes from another build, and when it
serves another web files directory than the refreshed definition selects.
`serviceWebDist` in [`web_lifecycle.go`](../cli/internal/cli/web_lifecycle.go)
selects that directory the way the gateway does, and the check after the restart
compares the replacement's `web_dist` with it. Refreshing a stopped service
writes the definition for its next launch. A refresh from another shell keeps
the saved `ALBEDO_WEB_DIST`, `ALBEDO_DAEMON`, and `ALBEDO_ROOT` values when that
shell gives no replacement. On macOS, stopping and starting the CLI service
reloads the plist. Stop a detached gateway before you install.

On Linux, retrying an install that left the unit disabled enables the unit and
starts it. An enabled unit that sits stopped stays stopped on a refresh. The CLI
checks for systemd drop-ins before it controls an existing CLI registration. It
refuses an override it does not support. It also checks that the definition the
manager loaded under the registration's name is this home's file: on Linux the
loaded `FragmentPath` is the unit file and its `Environment` sets this
`ALBEDO_HOME`, and on macOS a loaded job's plist path and `ALBEDO_HOME` match.
Another home's or another tool's definition under the same name is refused
before the CLI asks the manager to stop, start, or refresh anything.
[Web service discovery](../cli/internal/loginservice/web.go) owns these checks.

`albedo web status` and `albedo web status --json` inspect the service
registration, the manager state, and the live listener. They start no daemon.
`albedo web --stop` stops the gateway. `albedo web uninstall` removes the CLI
registration. The older `--allow … --save` form still saves network choices, and
`--save` on its own forgets them. Home Manager owns its service definition. Read
the
[Home Manager web service](../docs/home-manager.md#run-the-web-gateway-at-login).

## Session navigation

On phones, [the session picker](../web/src/lib/SessionPicker.svelte) opens the
chosen chat and dismisses the drawer even when that chat is already visible.
[Phone history](../web/src/lib/layout.svelte.ts) adds an entry when the
selection changes. On desktop, [the app palette](../web/src/App.svelte) shows a
chosen session in full screen when a full-screen chat is already open.

[The session store](../web/src/lib/sessions.svelte.ts) looks up records that are
outside the session list when a chat opens. If the client learns about the
session while that lookup is pending, the open uses the record the client
already holds.

## Session filters

A session query in the sidebar, the app palette, or the phone picker may carry
filter tokens: `is:worktree`, `is:pinned`, `is:archived`, `is:children`, each
negated with a leading `-`, and `wt` for `worktree`.
[`parseQuery`](../web/src/lib/session-filter.ts) takes them out and leaves the
text, which the daemon matches, so a result is not limited to the sessions the
list already holds. `is:children` lists sessions with a parent, which needs the
daemon's `scope=all`; [`sessionListQuery`](../web/src/lib/session-filter.ts)
adds it. Text matches a display name, an ID prefix, or the last segment of the
working directory. [`FilterMenu`](../web/src/lib/FilterMenu.svelte) opens a
dropdown from the funnel at the end of each search field. It opens upward from
the phone picker. [`FilterChips`](../web/src/lib/FilterChips.svelte) shows
active tokens separately from the search text. Click a chip to flip a default or
clear an override. [`FilterSuggest`](../web/src/lib/FilterSuggest.svelte) offers
token completions. The tokens become the daemon's `worktree`, `pinned`,
`archived`, and `children` list parameters. See
[HTTP sessions](../docs/http-sessions.md).

The `sessionFilter` browser preference holds default tokens, `-is:worktree`
unless changed. [The session store](../web/src/lib/sessions.svelte.ts) lists
under them while the search box is empty, and while the default only leaves
worktrees out, adds the pinned sessions it would drop so a pin never disappears.
Typing search text, or `is:children`, drops the saved defaults and lists under
only the tokens in the box, so a browse default never hides a search result; a
typed token still replaces the default's field when the box is empty. The chips
show only what applies. When that makes the filter differ from the default, or
the query has text, [`SessionSearch`](../web/src/lib/session-search.svelte.ts)
asks the daemon for it, with the text as `search`, fifty at a time, and the
sidebar asks for the next page as its end scrolls into view. Otherwise the
shared list serves the query. Do not filter a list in the client by a field the
summary does not carry, since the list holds only the newest sessions.

[New session](../web/src/lib/NewSession.svelte) uses only the saved worktree
filter when asking for [recent workspaces](workspaces.md#browsing). It does not
filter directories you browse or paths you enter.

## Streams and artifacts

The desktop palette lists artifacts by title. Choosing a result in its delete
menu opens a [confirmation dialog](../web/src/lib/DeleteArtifact.svelte).
Deletion removes every version. If the request fails, the dialog can refresh the
list so the user can check whether the artifact still exists.

[`stream.ts`](../web/src/lib/stream.ts) validates batches for session and
collection follows on both transports. A session reset applies its snapshot
before any events that follow it in the batch. The client ignores event types it
does not consume and still advances the session cursor after handling the batch.
Each WebSocket attachment has its own key. On resume, the browser keeps the last
consumed cursor and ignores frames for the stopped attachment, including its end
acknowledgement. Terminal failure batches leave that cursor intact. With SSE
fallback, hiding the tab cancels foreground follows waiting for a connection
slot as well as open connections.

The client also renders artifacts. The page from `albedo web` loads them from a
separate `/frame/` path in
[`Server.ServeHTTP`](../cli/internal/webui/server.go). That handler sends
sandbox headers and forwards artifact requests apart from authenticated `/api`
requests. A paired browser frames `/artifact-frame/` instead and answers its
requests over the paired connection. Read
[Artifacts](artifacts.md#serving-and-isolation) for both paths and for the
limits of the paired path.

[`DisplayView.svelte`](../web/src/lib/views/DisplayView.svelte),
[`DisplayNode.svelte`](../web/src/lib/nodes/DisplayNode.svelte), and
[`display.ts`](../web/src/lib/display.ts) render `display` trace activities from
`display(content, title=, description=)` as unified diffs, highlighted code, or
Markdown, opening a window on the canvas or in the zen desk / phone dock when a
live turn produces one (`Transcript.displayed`, `Board.displayShown`).

[`markdown.ts`](../web/src/lib/markdown.ts) renders Markdown with Words
(`@pierre/words`), a WebAssembly parser, which is why the page's policy allows
`'wasm-unsafe-eval'` (`appPolicy` in
[`server.go`](../cli/internal/webui/server.go)). `markdownView` patches the DOM
as a streamed reply grows: completed blocks stay and only the open end is parsed
again. Words drops raw HTML, so `prepareMarkdown` first writes tag-shaped text
outside code and maths as `&lt;`, and the reply shows `Vec<String>` or `<think>`
as written; it also turns `\(…\)` and `\[…\]` maths into the dollar delimiters
Words reads. Words draws maths as SVG itself; Mermaid diagrams go to Pele, and
code blocks that name their language to Pierre's highlighter
(`@pierre/highlights`), each loaded with the first block that needs it.
`vite.config.ts` stubs that highlighter only for `@pierre/diffs`. Links keep
only web and mail addresses and open in a new tab, and images become links
rather than loading. HTML hooks turn off Words' fastest streaming path, so a
reply carries only the hooks its text needs, and a streamed one leaves out the
scroll box for display maths until it ends. Do not add raw-HTML options or hooks
that pass text through unescaped.

## Unread chats

[`notifications.svelte.ts`](../web/src/lib/notifications.svelte.ts) marks pinned
sessions and chats on open boards unread when a turn ends, a blocking reason
changes, or agent mail arrives. One shared session-summary stream covers roots
and child agents, including chats on inactive boards. Records for chats on all
open boards load independently of their windows. Initial loads do not mark old
answers unread.

Dots appear beside chat titles and on their containing tabs and board tabs. A
rim light plays once unless the chat's board is visible or the chat is open
full-screen or on a phone. The browser window need not have keyboard focus.
Hidden chats in a visible board stay quiet too. Leaving the board does not
replay a skipped flash. Reduced-motion mode keeps the dots without the rim
light.

Selecting a chat in the focused browser window clears only that session.
Returning to the browser does not clear other chats. The browser title and
favicon count the same unread sessions. These cues need no system-notification
permission and reset on page reload.

## Chat attachments

The chat composer attaches images and other files from its picker, from paste,
and from a drop anywhere on the chat. [`main.ts`](../web/src/main.ts) stops a
file drop outside a chat from navigating the page. Images appear as tiles in the
editor. Other files appear as removable cards with a name and size.
[`Composer.svelte`](../web/src/lib/chat/Composer.svelte) and
[`Chat.svelte`](../web/src/lib/chat/Chat.svelte) own this presentation.

On phones, an empty unfocused composer shows one row with the message field, the
attachment button, and Send or Stop controls. Focusing the field expands it to
show model and reasoning controls. Drafts, attachments, pending reads, notices,
and edits keep it expanded. Moving focus into its toolbar or picker does not
collapse it. Desktop composers keep their existing layout, unless the browser
preferences turn on both compact title bars and the compact composer: then a
window's composer rests the same way at any width, with the context meter still
in sight. The composer uses the user-message bubble color instead of a
persistent outline. Controls in a composer use text and icons without pill
backgrounds, including the view openers compact title bars move there. In a
title bar, the same controls sit on chips. Every composer keeps the same places:
context, model and view openers at the start of its row, and the attachment,
pop-out and Send at the end, resting or not.

[`attachments.ts`](../web/src/lib/chat/attachments.ts) reads files and checks
the browser limits in `attachmentProblem`: ten images, ten other files, and 20
MiB of decoded bytes for both kinds together. These limits keep a send inside
what the daemon accepts. They are not authorization. The daemon checks its own
bounds and can still reject a send. See
[input admission](../docs/http-sessions.md#input-admission-and-outcomes).

[`Draft`](../web/src/lib/chat/drafts.ts) owns the attachments of an unsent
message, by session, so they survive a board switch. It reads files one at a
time and reports the result even if the composer unmounted meanwhile.
`Draft.reading` and `Draft.problem` block Send while a read is pending or the
selection is over a limit. The send handler checks again before it clears the
draft. Do not clear a draft before that check, and do not drop files to fit a
limit. Let the user remove or split them. Moving a draft into a canvas note
moves its prose. Image tiles and file cards stay in the chat.

Attachment bytes live only in memory. The draft text is saved to `localStorage`
without its `[Image #n]` markers, and a page reload loses its images and files.
Other text is kept as typed. Literal text that looks like a file label, such as
`[File #1: notes.txt]`, stays in the draft and the message.

Generic files require a local workspace, because the daemon saves them on its
own host and gives the model their path. For a remote-workspace session, the
composer accepts images and refuses other files. The daemon rejects them too.

[`Transcript`](../web/src/lib/transcript.svelte.ts) keeps a pending send's
payloads in memory. A reload drops that copy, including a failed send that was
waiting for retry. Retry resends the same input ID with the same text and
attachments. `Transcript` uploads each image or clip as its own bytes through
`uploadMedia` before the message that names it, keeping one upload ID per
attachment so a retry repeats the same intent. A failed upload fails the send
like a refused message. See [media uploads](media.md#raw-uploads). When a stop
cancels queued sends, `Transcript.take` returns them and `Draft.restore` appends
their text and attachments to the draft. A restored selection can exceed the
limits, so Send stays blocked until the user removes some. A committed message
shows file cards only from the history entry's `files` metadata, never from its
text. Images use the entry's image references. Saved bytes can expire while the
history remains. See
[saved pastes and uploads](kernel-state.md#saved-pastes-and-uploads) and the
[uploaded-file rules](contributing.md#handle-uploaded-files).

While a reply streams, `Transcript` keeps the live text or thinking visible
until a successful history read takes over. History can arrive ahead of the
stream notification. The first remaining live segment’s history boundary
determines which durable replies the chat can already show.

If the first history read fails, a later successful poll can open the
transcript. `Transcript` uses that newest page's older cursor and clears the
load error.

In [the chat list](../web/src/lib/chat/Chat.svelte), the reader's current row
stays mounted while an older page changes the virtual range. When the reader
scrolls up, the chat uses that row's measured position to hold their place. When
a chat remounts, it loads pages until it finds the saved row, mounts that row,
and returns to the saved fraction of its height.

[`VirtualList`](../web/src/lib/chat/virtual.svelte.ts) owns the room the undrawn
rows take: padding above and below the drawn rows, and a margin above a row that
follows a gap. It sets that room from the rows in the DOM before it measures
them or the chat reads the reader's place. The markup must not compute it.
Svelte can add and drop rows a flush before it updates the rows it keeps, and
room computed there was a whole chat off when the place was read, which sent the
reader to the end.

[`QueuePanel.svelte`](../web/src/lib/chat/QueuePanel.svelte) sits above the
composer while anything waits in the session's [inbox](inbox.md). It lists what
waits, in the order the session will read it, and drops, reorders, or clears it
through the queue routes. `Transcript.queue` holds that list and reads it again
when the stream says the queue changed. A send the inbox holds leaves the
transcript's pending rows and shows only in the queue until it is committed. The
queue also shows why a turn can't start.

[`WorkSteps.svelte`](../web/src/lib/chat/WorkSteps.svelte) also renders images
from tool results, including `show_image`, using their history image references.
Audio and video clips, in messages and tool results, play in
[`Clips.svelte`](../web/src/lib/chat/Clips.svelte) instead (see
[audio and video input](media.md)). These previews remain visible when tool
details collapse. Both message attachments and tool strips build thumbnail `src`
and `srcset` attributes through `thumbnailSource` in
[`transcript.svelte.ts`](../web/src/lib/transcript.svelte.ts), requesting
`?edge=256` at 1x and `?edge=512` at 2x (served as lossy WebP) when an image is
larger, and decode asynchronously so Chrome caches thumbnail bitmaps rather than
full-resolution screenshots. Modified clicks and
[`ImageGallery.svelte`](../web/src/lib/chat/ImageGallery.svelte) keep the
original full-resolution image URL; the gallery mounts only the active slide and
its immediate neighbors. Selecting an uploaded image or tool preview opens the
shared [`ImageGallery.svelte`](../web/src/lib/chat/ImageGallery.svelte)
full-screen viewer, modelled on the Bluesky web client's lightbox. It browses
the existing image strip: one message for uploads, or one tool-work stretch for
tool images. The side buttons, Left/Right arrow keys, and a sideways drag page
through it without wrapping. Double-click or double-tap, a pinch, or Ctrl-wheel
zooms, and a zoomed image pans. A vertical swipe, a click beside the image,
Escape, or Close dismisses it and returns focus to the selected preview. A tap
toggles the controls. The options menu opens the original in a new tab,
downloads it, or shares or copies its link. Modified clicks keep the original
image URL available in a new tab.
[`lightbox.ts`](../web/src/lib/chat/lightbox.ts) holds the gesture and spring
state, a port of the `@oomfware/lightbox` engine with no DOM. Markdown image
syntax remains a link, not an automatically loaded remote image.

## Context controls

[`ContextChip.svelte`](../web/src/lib/chat/ContextChip.svelte) owns the chat's
context popup and undocked context meter. Its strategy menu selects a
[compaction strategy](compaction.md) and independently toggles the notes layer
for that session. These choices do not change global defaults. Changes made
during a turn queue until the session is idle, then save and reload its
extensions before any queued compaction. Its breakdown splits media into images,
audio and video by the context summary's `media_tokens`
([context inspector](context.md#request-composition)).

## Reasoning controls

[`ModelPicker.svelte`](../web/src/lib/chat/ModelPicker.svelte) places the model
and reasoning words beside the composer in canvas windows, focused chats, and
phone chats. The title bar keeps view openers. The compact composer preference
moves a window's model and context controls up to its title bar, unless title
bars are compact too. A bar too narrow for its chips folds them into its window
menu. Undocked controls use the same selection and save lane. Bare monochrome
provider marks reuse
[`ProviderIcon.svelte`](../web/src/lib/settings/ProviderIcon.svelte) and its
extension and endpoint mapping beside the selected model and picker group
headings. On phones the model picker opens a native modal sheet that follows the
visual viewport above the keyboard. Opening the sheet focuses its close button;
search opens the keyboard only when tapped. Dialog and menu touches do not start
the phone composer's session-drawer gesture.

[`EffortBar.svelte`](../web/src/lib/EffortBar.svelte) opens a level menu
directly above its button. The menu floats out of a canvas window's clipping and
accounts for chat zoom. On phones it is a bottom sheet. The actual default level
carries its source annotation. Choosing that row returns to following the
default. Unknown defaults stay unknown. Arrow keys move focus, Enter selects,
and Escape closes without saving. Model details contain the profile-bypass
action. Changes affect this session. Profile defaults are under **settings**,
**providers**, **advanced**.

During session creation, selecting a model advances to the task. Its reasoning
word opens the same menu. The model lists and composer prefer catalog display
names, with the API ID as a fallback. The model names browser preference picks
IDs, lowercase names, or names as the catalog writes them, everywhere, through
`modelName`, `effortName` and `nameCase` in
[`modelEffort.ts`](../web/src/lib/modelEffort.ts). Only IDs join the model and
its level with a colon. IDs and catalog names both remain searchable, and IDs
appear in model row tooltips. [Models](models.md#reasoning-defaults) owns
persisted choices and provider resolution.

## Menus

[`Menu.svelte`](../web/src/lib/Menu.svelte) is the one dropdown: the window
menu, the view openers' lists (through
[`MenuButton.svelte`](../web/src/lib/MenuButton.svelte)), the reasoning menu,
the compaction strategy menu and the image viewer's options. It owns the pane,
the row style (`.item` buttons and links, or buttons straight in a list item), a
row's trailing `.note`, closing on an outside press or Escape, the arrow keys,
and giving the focus back to its button. Opening one focuses the pane, not a
row, so a click shows no focus ring, unless something inside already took the
focus. `wide` gives a pane that holds its own content instead of rows, like the
model picker's search on desktop, the same look without the row-sized width and
height. Use it for a new dropdown instead of styling another pane. The fold pane
of a row of controls and the phone's model sheet are not menus.

## Scrolling tiles

On a tiled board, [the dock](../web/src/lib/tiles/dock.svelte.ts) uses the
outermost left and right edges of a column for insertion. The insertion line
moves a whole column with its width or gives a window taken from a stack or tabs
its own column at the width it had before the drag. A half-tile preview still
splits the target.

[The layout tree](../web/src/lib/tiles/tree.ts) keeps the widened row's span in
board-width units. [BoardView](../web/src/lib/tiles/BoardView.svelte) positions
that row inside a clipped viewport. The board has no scrollbar or pan gesture.
Each open board keeps its strip offset across board switches. Shift with wheel
down or up [focuses the next or previous column](../web/src/lib/tiles/focus.ts),
starting from the selection rather than the pointer. Selecting a fully visible
window leaves the view still. Selecting a window outside the viewport reveals it
by its hidden edge. Scrolling inside a chat or code view belongs to that window,
not the board. Ctrl+Shift with wheel down or up
[steps through open boards](../web/src/lib/boards.svelte.ts), wrapping at the
ends.

The optional **Focus on hover** browser preference selects a tiled window when
the mouse moves into it, without revealing its column. Clicking the same tile
still reveals it. An editor keeps its typing focus. Moving the view under a
stationary pointer does not take selection back from the wheel.

[A Ctrl + right-button grab](../web/src/lib/tiles/resize-grab.ts) fixes the
edges from the initial press. [The web client](../web/src/main.ts) reserves
Ctrl + right-click throughout the app and popout documents, even outside a
board. An unmodified right-click keeps its menu.
[`planResize`](../web/src/lib/tiles/resize.ts) measures the outer column's width
and the nearest vertical split's height once. Horizontal grabs snap the column
to half the viewport minus half a gutter, or align the moving edge with either
visible board edge. A reachable board edge wins over a half-width stop within
its release distance. Offscreen half-width stops are not offered. The targets
are measured at press time, before a left-edge drag moves the camera. A
left-edge drag offsets the view by the width change to keep the opposite edge
still. The root row can be narrower than the viewport, even with only one
window. Stacked siblings share the remaining height subject to their minimum
sizes. When a grab moves a horizontal divider, it can snap to the height of a
visible divider in the branch immediately to its left or right. Only the grabbed
stack changes. BoardView draws a labeled guide from the snap held by the resize
planner. Both axes use the visible board width at the start of the grab. Snaps
engage within 1.2% of that width (up to 12 CSS pixels) and release past 2% (up
to 20). The guides are part of the drag preview, never the saved layout. Release
records one undo step in `Board.finishResize`. Escape or lost capture discards
the preview.

Plain drags on [a tiled split handle](../web/src/lib/tiles/SplitView.svelte) use
the same guides and snap distances. `planGutter` changes only the two shares
beside the handle. Their total, the strip width, and other shares stay fixed.
Either side can reach half-width. A stop that would squeeze its neighbor under
its minimum is not offered. Arrow keys on a focused separator still nudge it
without snapping, and a double-click still evens the whole split.

For a menu that appears on a physical mouse but not in a browser test, add
`?input-trace` to the app URL. The [local readout](../web/src/lib/menu-trace.ts)
shows the loaded entry bundle, delivered button and modifier events, and whether
the page canceled the menu. It does not send or store the trace.

## Window zoom

A window's own zoom (Alt with the wheel or a pinch on a canvas, ⌥+, ⌥−, ⌥0, or
the window menu) is `zoom` in its board data: 50% to 200% in 5% steps, left out
at 100%. `clampWindowZoom` in
[`board.svelte.ts`](../web/src/lib/board.svelte.ts) rounds it on every change
and on load. A pinch keeps its unrounded zoom while it lasts, so its small steps
add up instead of rounding away.

[`WindowFrame.svelte`](../web/src/lib/nodes/WindowFrame.svelte) lays a zoomed
body's view out at the body's size divided by the zoom and scales it up with a
transform, so lines break as they would at that size. Do not zoom a window with
CSS `zoom`: in Chrome on macOS, every level keeps a new set of font instances,
about 10 MB for each level a chat visits, and never frees them. The body's
`--window-zoom` and `board.zoomOf` say what a view is drawn at, for a view that
undoes the scale, like a canvas that would blur under it.

The transform has consequences for what a window holds:

- A `position: fixed` element inside it is placed in the view, not the page. A
  pane that must leave the window goes in the top layer (a popover or a modal
  dialog), like `Menu.svelte`'s `float`. The top layer is drawn at the page's
  scale, not the window's.
- The wheel scrolls a zoomed window by the same CSS pixels as at 100%, which on
  screen is the zoom times as far, as on a zoomed canvas.
- Measure with `getBoundingClientRect` over `offsetWidth`, as
  [`popover.ts`](../web/src/lib/popover.ts) does, to find the scale an element
  is drawn at.

## Personas

Settings → personas uses
[`PersonasSettings.svelte`](../web/src/lib/settings/PersonasSettings.svelte) to
create, edit, duplicate, export, and archive catalog entries. Edits send body,
include paths, metadata, and optional model/effort defaults to the catalog; they
never write source files. Duplicates start as standalone copies of the saved
composed instructions, so relative includes from an external import do not break
in the new scope. Model defaults use the shared model and reasoning selector.
Reasoning defaults can remain unset or explicitly follow the profile, use the
model default, or select a supported level through the capability-aware
EffortBar; unknown stored explicit levels are kept rather than guessed. Save and
archive use the ETag of the inspected revision. Conflicts refresh the catalog
while retaining the error. The composed-instructions preview is read-only;
source includes are resolved by the service.

“Reload files…” explicitly scans the selected workspace and personal persona
folders. The UI reports unchanged items, conflicts, and invalid files rather
than silently overwriting a catalog revision. Reload does not watch files or
change existing sessions. The same Settings section can switch a selected idle
session to a discovered persona or clear it. Model and effort remain unchanged
unless “Apply available persona defaults” is checked. This is an explicit
configuration change; catalog edits and reloads do not live-select a persona.
The selector loads the full definition before submitting a generic prompt value
and separate assistant label. Defaults are ordinary explicit model/effort
fields, not a special core persona option. Successful saves, imports, archives,
and file reloads refresh the session switcher's choices without discarding an
in-progress selection.

[`NewSession.svelte`](../web/src/lib/NewSession.svelte) offers persona selection
before model choice. A workspace change clears the selection and ignores stale
discovery replies. Model and effort controls stay disabled while discovery is
pending. A missing optional catalog preserves ordinary creation. A persona's
model can be selected even when its known profile omits that model from the
catalog. Explicit model and effort choices still override persona defaults;
confirming a model retains a manual effort choice.

Historical assistant entries keep a non-default speaker name captured when they
were written. The history wire omits the ordinary `albedo` name; clients treat a
missing name as `albedo`, which uses the global assistant-name setting for
display rather than the session's current assistant label. Live output uses
`assistant_name` from the current session configuration. The pinned name also
labels the ordinary composer placeholder. Notes, moved or locked states keep
their own placeholders. Application branding, session titles, roles, and model
display names remain separate. See [persona contracts](personas.md).

## Settings

In **appearance**, **assistant name** sets the sender label above replies across
all web and terminal clients connected to the daemon. Press Enter or leave the
field to save. Clear it to restore `albedo`.

[`Settings.svelte`](../web/src/lib/Settings.svelte) owns the settings interface.
The **extensions** directory lists enabled services and extensions with declared
fields. Choose an entry to configure it, **manage extensions** to change which
ones are enabled, or **all settings** to search every declaration. The client
builds [settings panes](extensions.md#settings-panes) from the global inventory
and field declarations. The
[page heading](../web/src/lib/settings/SettingsHeading.svelte) displays them
with the scope. Use the
[settings pane](../web/src/lib/settings/SettingsPane.svelte) for vertical
spacing, [panels](../web/src/lib/settings/SettingsPanel.svelte) for related
controls, and the [empty state](../web/src/lib/settings/SettingsEmpty.svelte)
when a connection needs setup.

In **appearance**, theme and colour presets come first. Expand **custom
colours** for individual colours and theme import or export. **text** groups
sizes and font families. **layout** groups controls by canvas and boards,
sidebar, and chat windows.

[`prefs.svelte.ts`](../web/src/lib/prefs.svelte.ts) keeps the appearance in step
once the workspace loads. Before that,
[`first-paint.ts`](../web/src/first-paint.ts) applies the saved theme, colours,
text sizes, and font stacks, so the pairing screens and the startup error use
them. The Vite build bundles it into the inline script in
[`index.html`](../web/index.html), which runs before the first paint, and the
content policies allow that script by its hash. It reads the text sizes and font
stacks with the workspace's own rules in [`type.ts`](../web/src/lib/type.ts) and
[`fonts.ts`](../web/src/lib/fonts.ts). It only reads storage, and it must import
nothing but such pure rules: never boards, the API client, or Svelte state.
[`fonts.test.mjs`](../web/scripts/fonts.test.mjs) checks that it writes the
stacks the workspace writes.

In [all settings](../web/src/lib/settings/ConfigurationSettings.svelte), expand
a category to edit its fields, or filter to see matching fields across
categories. Collapsing a category or filtering the form keeps pending edits.
Save and revert apply to all edits.

The [sidebar icons](../web/src/lib/settings/SettingsIcon.svelte) use Lucide. The
extensions directory lists tools by name.

Use the grouped sidebar in a wide window or the section picker in a narrow
window. Model accounts live under **providers**. For a service account, open
**extensions** and choose the tool. See the
[client conventions](contributing.md#preserve-client-conventions) for settings
labels. Other settings pages include [web search](web-search.md),
[webhooks](webhooks.md), and [Discord](discord.md). Their services enforce the
corresponding daemon-side rules. A client view is not an authorization boundary.

[`AccountsSettings.svelte`](../web/src/lib/settings/AccountsSettings.svelte)
shows provider accounts grouped by service: Claude, ChatGPT and Gemini first,
other sign-in services, then one API keys group. On first run, the same provider
list offers every model sign-in the browser supports and a separate option for
an API key or endpoint. The service names and model blurbs live in one table,
`services` in [`providers.ts`](../web/src/lib/settings/providers.ts). Profiles,
setups, endpoints and protocols stay reachable only under Advanced, which reuses
the per-provider
[`ProviderCard.svelte`](../web/src/lib/settings/ProviderCard.svelte) and
[`ConnectProvider.svelte`](../web/src/lib/settings/ConnectProvider.svelte). Do
not show profile or provider wording outside Advanced.

Rotation is set per service, while the daemon stores it per profile.
[`accounts.ts`](../web/src/lib/settings/accounts.ts) owns the mapping. It reads
the order and mode from the service's lead profile (the default profile when it
is that service's, else the first that rotates, else the first). A write is one
settings patch that gives every following profile of the service the same
`account_ids`, `rotation` and a cleared `account_id`. Profiles pinned with
`account_id`, and profiles answering with a key saved on themselves, do not
follow. [`accounts.test.mjs`](../web/scripts/accounts.test.mjs) checks these
choices. Keep the mapping there rather than in the page.

Sign-ins run inline as a row of their service's group through
[`SignInRow.svelte`](../web/src/lib/settings/SignInRow.svelte), which shares
[`SignInFlow`](../web/src/lib/settings/sign-in-flow.svelte.ts) with
`SignIn.svelte`. The page asks nothing else on a sign-in: when it completes, the
page reloads `/auth` and the providers group, because the daemon creates or
joins the service's profiles (see [authentication](auth.md)). Sign out never
asks the page to repair profiles first. Its confirmation states what happens
next. [`ToolSignIns.svelte`](../web/src/lib/settings/ToolSignIns.svelte) shows
the selected tool’s service accounts (`kind: service`) alongside its settings. A
saved account remains accessible when its extension stops offering sign-in.

The [HTTP API behavior guide](../docs/http-api-design.md) defines the browser
client's ordering and recovery obligations. [OpenAPI](../docs/openapi.yaml) owns
its wire shapes.

## Board parking and catalog cache

[`hosts.ts`](../web/src/lib/tiles/hosts.ts) keeps windows of up to
`prefs.keptBoards` (1–6, default 3: active plus two parked; configured under
Settings → Layout) recently visited open boards parked in its off-screen
`#parking` container (`visibility: hidden`, `contain: strict`) across board
switches instead of unmounting them. Chats, scroll offsets, iframes, and WebGL
terminals survive board switches and reattach with `moveBefore`; closing a
window, closing a board tab, or deleting a board drops them so `#collect`
unmounts them on the next frame. The board being left is parked before it goes:
the setter of `boards.active` calls `hosts.shelter(id, false)`, because Svelte
takes the board view, and every slot in it, out of the page in the same flush,
and Chrome clamps a scroller carried out of the page that way to its top before
`release` can park it. `shelter`'s `back` false keeps those windows parked
instead of putting them back into slots that are about to go. A parked host also
carries its own `visibility: hidden`, cleared after it moves back into a slot.
Without that, Chrome can keep the parking's inherited `visibility: hidden` on a
host that `moveBefore` returns to its slot, and the window stays invisible. A
window in a slot reads its owning board via `windowBoard()` in
[`boards.svelte.ts`](../web/src/lib/boards.svelte.ts) (`BOARD_CONTEXT` set in
[`WindowSlot.svelte`](../web/src/lib/tiles/WindowSlot.svelte)) rather than
`boards.board`, so parked windows stay isolated from the active board.

`profiles()` and `models()` in [`api.ts`](../web/src/lib/api.ts) coalesce
concurrent calls and keep a 10 s cache cleared on `providers` ETag updates and
`/settings`, `/auth`, or `/reload` writes.
[`ModelChoice.svelte`](../web/src/lib/ModelChoice.svelte) seeds from
`peekProfiles` and `peekModels` so the model picker renders cached rows on its
first frame without a spinner.

## Motion and streaming costs

A busy session's face, [`LiveFace.svelte`](../web/src/lib/LiveFace.svelte),
steps on one shared clock in [`live.svelte.ts`](../web/src/lib/live.svelte.ts).
Every frame of its animation sits laid out in one grid cell, and a tick only
moves the colour to the next one. Changing the face's text instead lays out the
whole page and makes Chrome hit-test it again for hover; toggling visibility
skips the layout but rebuilds the compositor layers. Both cost the page a frame
of main-thread work twice a second for every streaming session in the rail.
Giving the face its own compositing layer does not help. The `animateFaces`
browser preference ("animate session faces") and
`prefers-reduced-motion: reduce` hold every face on its first frame and stop the
clock; offscreen faces and hidden tabs pause it too.

The `blinkCursor` preference ("blink terminal cursor") is xterm's `cursorBlink`
in [`PtyView.svelte`](../web/src/lib/views/PtyView.svelte), read when a terminal
opens.

A chat that follows the end of a running turn hides an overlay scrollbar, which
otherwise fades in and out on every streamed update.
[`scrollbars.ts`](../web/src/lib/scrollbars.ts) tells overlay scrollbars from
ones with a gutter, as Chrome draws on Linux and Windows. A gutter scrollbar
stays, since hiding it would reflow the chat at the start and end of each turn.

## Terminals

The browser's terminal views attach over the WebSocket route in
[`http_terminals.gleam`](../apps/albedo/src/albedo/http/http_terminals.gleam).
The socket attaches from its first message, not from Mist's `on_init`. Mist
closes a socket whose `on_init` takes over 500 ms, and starting a terminal waits
for its PTY helper, which a loaded host can take longer than that to launch. The
[terminal manager](../apps/albedo/src/albedo/commands/terminals.gleam) is one
registered process that maps terminal ids to workers and allows at most 32
terminals. Each worker owns a `python/albedo_pty.py` port. It keeps the last 256
KiB of output for reattachment. It serves attach, resize, input, signal and stop
before PTY output. When the shell exits on its own, the
[PTY helper](../python/albedo_pty.py) waits for output credit and drains pending
bytes before sending the exit frame. A watcher that falls behind gets its output
held, at most 64 KiB, with a marker for skipped bytes. An unwatched terminal is
stopped after 30 minutes, or 5 minutes once its shell exits. Keep terminal
policy in the Gleam module and open the port through
[`albedo_ports`](../packages/albedo_ports/src/albedo_ports.gleam).

An attach with `restart=true` stops the terminal's worker and starts a new
shell. [`PtyClient`](../web/src/lib/terminals.svelte.ts) sends it for one attach
only, after an explicit restart while disconnected. Its `reconnect` attaches to
the same shell, and the error banner's retry uses it. Automatic reconnects after
a dropped socket never replace the shell. Do not keep restart in options that
later attaches reuse.

[`PtyView.svelte`](../web/src/lib/views/PtyView.svelte) draws with xterm's WebGL
renderer. Its cursor blinks from a 600 ms timer; the DOM renderer's CSS blink
animation keeps a focused page drawing 60 frames a second. Chrome keeps 16 WebGL
contexts per page and takes the oldest back when another is made. xterm waits 3
seconds for a lost context to come back, then the view drops the addon and the
terminal stays on the DOM renderer, keeping its buffer. A browser without WebGL2
starts on the DOM renderer. Each WebGL terminal holds its own glyph atlas and
canvas, so many open terminals cost more memory than they do on the DOM
renderer.

A canvas scaled with its window is a stretched bitmap, so a terminal on the
board undoes the zoom it is drawn at, `zoomOf` its window: its box is that many
times larger and scaled back down, and its font that many times bigger. Its text
is then drawn at screen resolution, and pointer events land on the right cells:
xterm divides a pointer's offset on screen by its unscaled cell size. The font
follows 150 ms after the zoom stops changing, so a pinch stretches the old
bitmap and rebuilds the glyph atlas once. This relies on the window's body being
scaled with a transform: a CSS-zoomed ancestor changes the device-pixel size
xterm reads for its canvas, and the text blurs.

A bitmap at a fraction of a pixel is sampled between pixels and blurs too, and a
canvas's pan and zoom leave windows at any position. 150 ms after a pointer,
key, wheel or resize event, or a change of the canvas's view, the terminal
nudges its box by under a device pixel so its canvas starts on the pixel grid.
The window's zoom and the terminal's undoing of it multiply to a hair off 1 at
most zooms, which Chrome smooths as a scaled bitmap, so while the zoom holds
still the canvas is sampled nearest-neighbour (`image-rendering: pixelated`). A
pinch in progress stays smooth.

## Moving a session

`/cd` to another host's folder opens the
[question dialog](../web/src/lib/chat/CdDialog.svelte). Its state lives in
[`cd.svelte.ts`](../web/src/lib/chat/cd.svelte.ts), which mirrors the
[terminal's question box](tui.md#moving-a-session). It asks the daemon's
preflight, then starts and follows the move.

A target that can't take this daemon's data refuses in the preflight or when a
move reaches staging. `refusal` reads `transfer_target_older`,
`transfer_extension_unavailable` and `transfer_unsupported` in the terminal's
words. Only an older target is asked to update albedo. The target's own words,
which name what it lacks, follow in smaller monospace text for debugging. Other
refusals show their reason as it came. The rules behind the codes are in
[moves between versions](workspaces.md#moves-between-versions).

## Text sizes and weights

[`app.css`](../web/src/app.css) owns the type scale: eight sizes (`--type-2xs`
10px through `--type-3xl` 24px) and three weights (`--weight-regular`,
`--weight-medium`, `--weight-strong`). Write every font size as one step times
the scale of the surface it sits on, `calc(var(--type-sm) * var(--ui-scale))`
for the chrome or `* var(--canvas-scale)` inside canvas windows.
[`type.ts`](../web/src/lib/type.ts) sets both scales from the text size
settings.

Each size and weight of a system font is a font instance the browser keeps for
the life of the page, about a megabyte each on macOS. Do not add sizes between
the steps, `em` or percentage sizes that multiply a parent's, or fluid sizes
such as `clamp()` with `cqw` or `vw`: each mints instances of its own. Bold
elements (`b`, `strong`, `th`, headings) take `--weight-strong` instead of the
browser's 700. Phone inputs keep a 16px minimum so iOS does not zoom into them.

iOS 26 and later blur the top of an installed web app under the status bar.
WebKit skips the blur when the topmost box at the middle of the top edge is
fixed or sticky, nearly full width, more than 10px tall, and has a background
colour. `.top-edge` in [index.html](../web/index.html) and
[app.css](../web/src/app.css) is that box, and it paints nothing. The status bar
takes the colour the strip declares, so the strip names the colour of the bar
under it in each layout. Do not add `apple-mobile-web-app-status-bar-style` with
`black-translucent`, which keeps the blur. Do not put a narrow fixed element
over the top centre of the page above `--z-top-edge`.

## Manual web review

Use the [UI review kit](../test/manual/ux/README.md) for seeded browser reviews,
scenario helpers, evidence capture, and private-resource cleanup. These manual
checks are separate from the automated gate.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Terminal client](tui.md)
- [Context inspector](context.md)
- [Artifacts](artifacts.md)
- [Workspaces](workspaces.md)
