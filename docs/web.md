# Web client

The web client is a canvas of chat windows on a desktop and one chat at a time
on a phone. It talks to the same daemon and the same agents as the terminal
client, so you can start something in one and pick it up in the other.

![The web client's canvas: chats, a review with notes tied to its lines, a terminal and an artifact.](web-canvas.png)

## Open it

```sh
albedo web
```

This starts the daemon if none is running, serves the client on
`127.0.0.1:4317`, opens your browser, and prints its link. The process that
serves the client is the gateway. A loopback-only gateway opens without sign-in
by default. A gateway shared on a network or published through a proxy prints a
sign-in link. When the gateway has an address your phone can reach, it also
draws a QR code in your terminal.

The gateway keeps running after the command returns:

```sh
albedo web --stop         # stop serving
albedo web --foreground   # serve in this terminal until Ctrl-C
albedo web --no-open      # print the link without opening a browser
albedo web --port 0       # pick a free port
```

With the Nix package this works straight away. From a checkout, build the client
once first:

```sh
npm --prefix web ci
npm --prefix web run build
```

## Updating

Running `albedo web` when a gateway is already running reuses that process
instead of starting a new one. The gateway reads the built client from disk on
each request, so a new build of the client shows up on reload. The running
`albedo-web` binary supplies the tag that marks the page as served by a gateway
and HTTP headers such as `Content-Security-Policy`. The gateway therefore has to
restart after an upgrade.

The following actions restart the gateway on the new build, with the same
options and sign-in key:

- Upgrading the deb, rpm, or Arch package restarts a gateway that runs as a user
  service. That covers the service from `albedo web install` and the Home
  Manager unit.
- A Home Manager switch to a new package restarts the Home Manager gateway.
- The next `albedo web`, `albedo web install`, or `albedo` that restarts the
  daemon for a new build replaces a background gateway that runs another build.
  This covers a gateway started with plain `albedo web` and the AppImage.

If none of these actions has run, restart the gateway yourself:

```sh
albedo web --stop
albedo web
```

The CLI restarts only a gateway that it can confirm is its own. It leaves the
following gateways running and prints the restart commands:

- A gateway that was already running when you upgraded from a release without
  this check.
- A gateway that runs in the foreground.

Until you restart such a gateway, its page shows the pairing screen instead of
your sessions. Stopping a gateway that requires sign-in keeps its key, so
signed-in browsers stay signed in.

From a checkout, rebuild the Go commands together and rebuild the web client
before restarting:

```sh
go -C cli install -ldflags "-X main.buildRoot=$(pwd)" ./cmd/albedo...
npm --prefix web ci
npm --prefix web run build
albedo web --stop
albedo web
```

Installing only `./cmd/albedo` leaves the separate `albedo-web` binary on its
older build. If the browser shows a `Content-Security-Policy` error blocking
WebAssembly (such as `WebAssembly.Module()` blocked by `script-src`), the
running `albedo-web` is older than the built client and does not yet include
`'wasm-unsafe-eval'`. Update `albedo-web` and restart it with
`albedo web --stop` followed by `albedo web`.

## Run at login

`albedo web install` installs the gateway as a systemd user service on Linux or
a LaunchAgent on macOS. It serves loopback by default. To serve a home network,
use `albedo web install --allow 192.168.1.0/24`. If a detached gateway is
already running, stop it with `albedo web --stop` before installing.

Use `albedo web status` or `albedo web status --json` to check the listener and
service. `albedo web --stop` stops the gateway until you start it again or log
in. `albedo web uninstall` removes its CLI-installed registration. The daemon
continues running. To declare the gateway instead, enable the
[Home Manager web service](home-manager.md#run-the-web-gateway-at-login).

## Use it from your other devices

Anyone holding a sign-in link controls the daemon, so only open the client to
your own devices.

- **Tailscale**: on a machine signed in to Tailscale, `albedo web` also serves
  your tailnet and prints a link with the machine's tailnet name. Open that link
  on your phone or another computer. `albedo web --local` serves this machine
  only.
- **A home network**: `--allow` serves a network instead of the tailnet. Only
  devices on an allowed network can connect.

```sh
albedo web --allow 192.168.1.0/24
albedo web --allow 10.0.0.0 --allow 100.64.0.0   # trailing zeros mean any: 10.0.0.0/8
```

`--allow` takes client networks. Give `0.0.0.0/0` or `::/0` to allow every
client in the corresponding address family.

- **Every time you log in**: `--save` remembers the allowed networks and
  installs a login service, so the client is always there. `albedo web --save`
  with nothing else forgets them and removes the service.
- **HTTPS on your tailnet**: `albedo web --tailnet-https` serves through
  `tailscale serve` on the machine's MagicDNS name. A page needs HTTPS for
  notifications and the clipboard to work. HTTPS certificates must be turned on
  for the tailnet.
- **Behind your own proxy**: `--public-url https://albedo.example` names the
  address the proxy serves, so the printed link and QR code use it. Set it for
  any proxy. It turns browser sign-in on by default. A gateway without sign-in
  and without this flag refuses requests that carry a proxy's forwarding
  headers.

If a sign-in link got somewhere it should not have, `albedo web --new-link`
replaces it and signs every browser out.

### Choose the listen address

Use `--bind-url` to choose the address the gateway listens on. Give an `http://`
URL with an IPv4 address or `localhost`. An optional port in the URL takes
precedence over `--port`. Port `0` picks a free port. `--local` requires a
loopback address.

```sh
albedo web --bind-url http://127.0.0.1:4317
albedo web --bind-url http://0.0.0.0:4317 --allow 192.168.1.0/24
```

`0.0.0.0` listens on all IPv4 interfaces. With a non-loopback bind and no saved
or explicit allowed networks, any peer that can reach the listener can connect.
The gateway prints links with the machine's reachable addresses. Use
`--public-url` separately when a reverse proxy gives the gateway an external
origin.

### Set the browser sign-in requirement

A loopback-only gateway without a public URL or Tailscale HTTPS opens without
sign-in. Other listeners require sign-in by default. Use `--no-auth=false` to
require sign-in even on loopback.

A gateway that opens without sign-in and has no `--public-url` refuses a request
that a proxy forwarded. The gateway recognises such a request by the
`Forwarded`, `X-Forwarded-*`, or `X-Real-IP` headers that proxies add. Without
this check, a proxy that rewrites `Host` to the loopback address would admit its
remote clients as local ones. The gateway cannot recognise a proxy that removes
those headers, so set `--public-url` for any proxy.

Without sign-in, the gateway trusts everything that can reach its port. On a
loopback-only gateway, that includes every account and every program on this
computer. Any of them can read sessions, run commands as you, and create a
pairing invitation that keeps working from another device. The default suits a
computer that only you use. On a shared computer, pass `--no-auth=false`.

With `--no-auth`, anyone who can reach the gateway and pass its network
restrictions can read sessions and control the daemon, including running
commands on the host. Use this setting only on an address or network whose
clients you trust with that access. The gateway prints a regular browser URL in
this mode.

```sh
albedo web --bind-url http://127.0.0.1:4317 --no-auth=false
albedo web --bind-url http://0.0.0.0:4317 --allow 192.168.1.0/24 --no-auth
```

For launch defaults, set `ALBEDO_WEB_BIND_URL` and `ALBEDO_WEB_NO_AUTH`, or put
the settings in `web.toml` under `ALBEDO_HOME` (normally `~/.albedo`).

```toml
[web]
bind_url = "http://127.0.0.1:4317"
no_auth = false
```

Flags take precedence over the environment, then the file. Leave `no_auth` unset
to use the automatic policy unless an environment variable or flag supplies an
override. For a CLI-installed gateway, set these options with
`albedo web install`. Stop and start a detached gateway to apply changes to its
settings. Home Manager uses its own
[declared options](home-manager.md#run-the-web-gateway-at-login).

## Pair a hosted browser

Pairing lets a browser on another device use Albedo on your computer. The
browser opens the hosted web client, which is the same web client served from a
website, and connects to your computer through a relay. The default website is
`https://app.albedo.sh`.

1. On your computer, run `albedo pair --name 'work laptop'`. You can also open
   **settings → pairing** in the web client that `albedo web` serves, enter a
   name, and choose **create invitation**. Both print an invitation link. The
   CLI also prints a QR code when the code fits the terminal.
2. Open the link in the browser that you want to pair. If you cannot open the
   link directly, open the hosted web client in that browser, paste the link
   into the **paste an invitation link** field, and choose **continue**.
3. Compare the computer ID in the browser with the computer ID that the CLI
   printed or that settings shows beside the invitation. If they differ, stop.
4. Choose **pair this browser**.
5. After the browser verifies the computer ID, choose **open albedo**.

The invitation link is private. It lasts five minutes and pairs one browser. A
new invitation replaces the outstanding one.

The name identifies the browser in the list of paired apps, so pick one that you
will recognize later. If you leave the name blank, the hosted web client
supplies a browser and platform label when it recognizes them. Otherwise the
name is `Browser` followed by the first eight characters of the pairing ID.

The same browser profile can reopen the hosted web client later without a new
invitation.

### Know what a paired app can do

Treat a paired app as you. Anyone who uses a paired browser profile can read
your sessions and files, and can start work that runs commands on your computer
as the daemon's user. Pair only with browser profiles that you trust with that
user's privileges.

A paired app cannot create invitations, manage paired apps, or change settings.
That restriction limits accidents. It is not a security boundary, because an app
that can run commands as your user can make those changes another way.

The following callers can create invitations, list, rename, and remove paired
apps, and disable pairing:

- Anyone who can open the web client that `albedo web` serves. If that gateway
  requires sign-in, pairing requires it too.
- The `albedo` CLI running as your user on your computer.

### Manage paired apps

```sh
albedo pair list
albedo pair rename <id> 'old laptop'
albedo pair revoke <id>
```

The **paired apps** list in **settings → pairing** and `albedo pair list` show
the name, pairing date, last connection, and pairing ID of each app.

- **rename** and `albedo pair rename` change the name. The app keeps its key and
  its access.
- **remove** and `albedo pair revoke` delete the app from the list and close its
  connections. The app needs a new invitation to connect again. Removal does not
  undo what the app did. Schedules and work that the app started keep running
  until you stop them.

To make a browser forget your computer, open **settings → connection** in the
hosted web client and choose **forget this pairing**, then **forget pairing**.
The browser deletes its signing key. Your computer still lists the app until you
remove it. A browser that pairs with another computer also stays on the list of
the previous computer.

### Change the web address or the relay

```sh
albedo pair config
albedo pair config --url https://albedo.example
albedo pair config --relay https://relay.example
albedo pair config --url default --relay default
```

Invitation links open `https://app.albedo.sh` unless you save another web
address. Use a website that you trust, because the website serves the code that
holds the browser's key. To save an address, set **web address** in **settings →
pairing** or run `albedo pair config --url <address>`. Later invitations from
settings and from the CLI use the saved address. To use another address for one
invitation, run `albedo pair --url <address>`.

The **relay** field and `albedo pair config --relay <origin>` select the relay
that paired apps connect through. If you change the relay, paired apps
disconnect until you pair them again.

To stop using a saved address, clear its field in settings or pass `default` to
`albedo pair config`. The web address returns to `https://app.albedo.sh`. The
relay returns to the daemon's `ALBEDO_IROH_RELAY` when that variable is set, and
otherwise to the built-in relay. `albedo pair config` with no flags prints both
addresses.

### Turn pairing off

To turn pairing off, run `albedo pair disable`, or choose **disable** and then
**disable pairing** in **settings → pairing**. The daemon cancels the
outstanding invitation and disconnects every paired app. The apps stay on the
list. Settings then shows **pairing is off**, and `albedo pair list` reports the
same state.

The daemon saves this state, and the state survives a daemon restart. If the
daemon is down, start it before you disable pairing. To turn pairing back on for
every paired app, create an invitation.

`albedo pair disable` does not stop the gateway. Use `albedo web --stop` for
that.

To host the website yourself, see the
[hosted client deployment](../robot-docs/web.md#deploy-the-hosted-client). For
the companion process that the daemon runs for pairing, see the
[companion lifecycle](daemon-lifecycle.md#hosted-browser-companion).

## Find your way around

- **New session**: pick a folder, a provider, a model, and an effort level. A
  folder can be on [another machine](remote-kernels.md).
- **Chats**: live, with images, `/` commands, and a model picker in the
  composer.
- **Tiles**: drag a window to the far left or right edge of a column. Drop when
  you see a line to add a column and scroll sideways to it. Move a little
  farther inside for a regular split, or into the middle for a tab. Moving a
  whole column keeps its width. Hold Shift and roll the wheel down to focus the
  next column or up for the previous one. Alt+Left and Alt+Right also focus
  neighbouring windows. The view moves only far enough to show the selection.
  Hold Ctrl+Shift and roll the wheel down or up to switch boards. Turn on
  **Focus on hover** in browser settings to select a tile under the pointer
  without moving the view.
- **Resize a tile**: hold Ctrl and right-drag from the left or right third of
  the window. The opposite edge stays put, and neighbouring columns keep their
  widths. Drag near the board edge to align with it, or near half-width to fit
  two equal columns and their gutter. Keep dragging to move past a snap. In a
  stack, grab the top or bottom third to change height, or a corner for both.
  Drag the horizontal divider near one in the column beside it to line them up.
  A labeled guide marks the edge or divider while it is snapped. Escape cancels.
  Drag the ordinary handle between two tiles to snap while trading space only
  between those two. Double-click the handle to even out the split.
- **Reviews**: read a turn's changes as highlighted diffs, tie notes to lines, a
  message, or a window, and send them back as one message.
- **Artifacts**: [pages Albedo makes for you](artifacts.md) open beside the chat
  that made them.
- **Everything else**: press `⌘K` for the command palette, or `?` for the keys.

![The web client tiled: three windows side by side.](web-tiling.png)
