# Artifacts

Artifacts are versioned web pages stored by the daemon. The
[artifacts extension](../extensions/artifacts/src/albedo_ext_artifacts/extension.gleam)
registers the service and Python host routes. The gallery is global and
artifacts outlive their originating session.

## The model's side

The [Python binding](../python/albedo_plugins/artifacts.py) exposes asynchronous
`artifacts.create` and `update`. Creation accepts one HTML string, a mapping of
files, or a directory. An update with `files` changes named paths and uses
`None` to remove a path. A directory replaces the tree. The binding requires the
entry file and rejects HTML with root-relative `src` or `href` paths.

A title-only update renames the artifact without creating a version. The
[ledger's `save` implementation](../extensions/artifacts/src/albedo_ext_artifacts/ledger.gleam)
distinguishes that path from saving new files.

Directory uploads skip `.git`, `.DS_Store`, `node_modules`, and `__pycache__`.
The binding limits a file to 16 MiB and a directory version to 64 MiB. It hashes
files, asks the host which hashes are missing, and uploads missing content.
`list`, `get`, `read`, `state`, `errors`, and `url` inspect saved artifacts.

## Storage

The [ledger](../extensions/artifacts/src/albedo_ext_artifacts/ledger.gleam) owns
artifact metadata, versions, file manifests, content hashes, state, and recorded
failures. `valid_path` and `valid_title` validate inputs. `save` records a
version.

Files are stored once by SHA-256 and shared between artifacts. A save uploads
its files first and names them in a version afterwards, so `missing` and `put`
mark each hash they report or store in `artifact_uploads`. `delete` removes the
files that no version names and that no save marked in the last hour. Do not
collect files by references alone: another session's save may be between its
uploads and its version. An abandoned upload is removed by the first delete
after its mark expires.

The [RPC handler](../extensions/artifacts/src/albedo_ext_artifacts/rpc.gleam)
connects kernel calls to the ledger.

## Serving and isolation

The [service](../extensions/artifacts/src/albedo_ext_artifacts/service.gleam)
handles artifact requests.
[`frame.resolve` and `frame.inject`](../extensions/artifacts/src/albedo_ext_artifacts/frame.gleam)
resolve files and insert the bridge into HTML before page scripts. The
[bridge](../apps/albedo/priv/artifacts/bridge.js) supplies page integration,
including persisted state. Artifact pages run in a sandbox with network access,
as declared in the
[extension instructions](../extensions/artifacts/src/albedo_ext_artifacts/extension.gleam).
Treat page content as executable code, not as trusted daemon code.

A page's `albedo.send(text)` posts to the chat as the person. Beside the chat,
[`PageHost`](../web/src/lib/artifacts.svelte.ts) sends up to five a minute from
one page and holds the rest until the person sends or discards them. In a tab of
its own, the page posts to the gateway's `.albedo/message` route, and
[`message.go`](../cli/internal/webui/message.go) refuses past the same five. A
page can claim that a click is behind any message, so neither trusts that claim.
Both guards' tests read the count and window from
[`artifact-message-limit.json`](../test/fixtures/artifact-message-limit.json),
so changing one guard fails the other's test until both agree.

The page that `albedo web` serves loads an artifact from the gateway's `/frame/`
route. [`Server.ServeHTTP`](../cli/internal/webui/server.go) sends a sandbox
`Content-Security-Policy` header on that route. The sandbox gives the artifact's
document an origin of its own.

A paired browser has no gateway and no `/frame/` route to load. A static site
cannot add one. The app therefore frames the static document `/artifact-frame/`
with the `sandbox` attribute. See
[`ArtifactView.svelte`](../web/src/lib/views/ArtifactView.svelte). The site also
sends a sandbox `Content-Security-Policy` for that path. Read the header rule in
[Deploy the static site](web.md#deploy-the-static-site). Either sandbox alone
gives the document an origin of its own, away from the app's key and data. The
framed document checks that its origin is `null` and does nothing when the check
fails.

The web build writes that document from
[`shell.js`](../web/artifact-frame/shell.js). The `albedo-artifact-frame` plugin
in [`vite.config.ts`](../web/vite.config.ts) bundles the file with its module
lexer into one classic script and writes it inline into
`artifact-frame/index.html`. A frame inside the page runs the same script from
its own text, so the document loads no other file. Keep it free of other
dependencies. The lexer is the asm.js build of
[`es-module-lexer`](https://github.com/guybedford/es-module-lexer), under the
MIT license, which the page carries in a comment. It needs no WebAssembly
compilation, so no script policy has to allow it.

The app answers that document's requests itself.
[`serveFrame`](../web/src/lib/artifact-frame.ts) takes each request over a
message port, fetches the file through the paired connection, and posts the
bytes back. The framed document then writes the artifact's page into itself, so
the page's scripts run in order as they do on a load.

`serveFrame` bounds what one preview holds, with the limits in `FRAME_LIMITS`.
It runs 6 requests at once, because the paired connection carries 32 streams
that the event stream, terminals, and other previews share. Up to 4,096 more
wait their turn, more than the 2,000 files a version can hold, so a page that
asks for all of its files waits rather than fails. Request bodies that wait may
hold 8 MiB. A request past either queue limit gets a 503. Once the replies being
read hold 64 MiB, the size of a whole version, each waits before reading more,
except the oldest, so one reply always finishes. `serveFrame` returns a function
that aborts the running requests, drops the waiting ones, and closes the port.
[`frameHost`](../web/src/lib/artifact-frame.ts) calls it when another document
in the frame sends a ready message, since a document sends one only as it
starts. A reload or a navigation to another copy of the document does that.
`ArtifactView` stops the host when its frame is removed and when the view goes
away. A document from elsewhere sends no ready message, so the requests already
running finish, but nothing new reaches the app.

The document keeps each file it loaded as a blob URL for as long as it lives,
since the page may still use any address it was given. It keeps up to 4,096
entries and 128 MiB, twice a version's limits, since a file can be kept both as
itself and rewritten as a stylesheet or module. Past either limit it refuses the
file. An element the page pointed at a missing or refused file gets an address
that fails to load, so the page sees the error. The document revokes its blob
URLs on `pagehide`.

A frame keeps its window when it navigates, so the window that asks to be set up
may hold another document by then. Each setup is therefore bound to one
document. `ArtifactView` makes a fresh token for each frame it mounts and puts
it after `#` in the document's address. The document makes a `MessageChannel`
and sends one end to its parent with its token. The parent answers only that
token, only once, and only on the port it received.

A frame inside the page is set up by the framed document, in the same realm as
the page's script. That script can replace any global or prototype, read every
attribute, and post to any frame. The top of
[`shell.js`](../web/artifact-frame/shell.js) states this threat model. The
document keeps each built-in it calls after the page runs before the page
exists, and calls those copies. `nest()` writes the document's own script into
the frame's `srcdoc` with a fresh token and keeps the setup keyed by that frame
element. A sandboxed frame is cross-origin to its parent, so only the page can
read the token. A ready message is answered once, only from the window of that
element and only with that token. The parent then makes a channel and posts one
end to that window alone. A sibling frame that replays the token, a document
that comes to be in the frame later, and the page's script get no port. The page
can still navigate its own frame with the token before the written document
arrives. That document then reads this artifact's files, as the page already
may. The app's `frameRequest` stays the outer bound on every port.

The framed document's address is the site's, so an address that the page writes
for one of its own files means nothing to the browser. The document therefore
answers each way a page names a file. It gives each file a blob URL and points
the reference at it:

- Markup: any element's `src`, `href`, `poster`, `data`, or `srcset`. It reads
  the attributes, not a list of element types.
- Later changes: the same attributes set by property or by `setAttribute`, on
  elements in the page or outside it, and markup added later. Each assignment or
  `removeAttribute` the page makes starts a new turn for that attribute, so a
  file still loading for an earlier value never overwrites a later one, even a
  value the browser loads itself.
- Stylesheets: `url()` and `@import` in any letter case, in files, `style`
  elements, and `style` attributes.
- Modules: static imports, and dynamic imports of a string, that name a file by
  a relative or absolute address. The lexer reports where each specifier lies,
  and the document rewrites only those ranges, so text that reads like an import
  inside a string or a comment stays as written. An import with attributes loads
  its file, as a stylesheet when its type is `css`, with the key `type` bare or
  quoted. Each module is imported by a made-up address of its own file. An
  import map written into the page before any module runs sends that address to
  the module's blob URL, so modules may import each other in a cycle. The page's
  own import map is merged into that one, and its entries that name the
  artifact's files point at their blob URLs. Keys are compared as the browser
  compares them, resolved against the document's address. The made-up addresses
  win over any spelling of them in the page's map. A page map that is not an
  object maps nothing.
- Requests: `fetch` and `XMLHttpRequest`. The bridge's saves use `fetch`. Both
  send the page's method and body through the same path. An asynchronous
  `XMLHttpRequest` then loads the reply's bytes from a blob, so its response
  type, events, and progress behave as usual. Its caller sees the reply's status
  and content type. The reply carries no other headers. A request the page gives
  up on, by `abort()`, by its `timeout`, or by a fetch's signal, sends its id to
  the app, which stops it and frees its place. A request's timeout runs from
  `send()`. A second `send()` before `open()` throws, as the standard says.
- Frames: a frame on another file of the artifact loads this same document
  inside it.
- Links: a click on a link to another page of the artifact asks the app to show
  that page.

An entry that is not HTML goes to the browser in an `object` element, which
shows any file the browser can show. A file that the browser cannot show in
place gets a download link. Do not add a case for a kind of file.

`frameRequest` in [`artifact-frame.ts`](../web/src/lib/artifact-frame.ts)
decides what the page may reach. The page stays untrusted. The function admits a
`GET` or a `HEAD` for a file under the artifact's own `/frame/{id}.{key}/` root.
It admits a `POST` only to that artifact's `.albedo/state` and `.albedo/errors`
paths. It refuses a path with a dot segment, a backslash, an empty middle
segment, or an escaped dot, slash, or backslash. An admitted request maps to
`/api/extensions/artifacts` plus the frame path. A folder maps to its
`index.html`, and the characters of a file name that
[`albedo-iroh`](../native/iroh/src/routes.rs) takes only when escaped are
escaped.

`albedo-iroh` takes no `#`, `?`, or `%` in a path, even escaped. A read of a
file whose name holds one maps to the service's file selector instead,
`/frame/{id}.{key}/{version}/.albedo/file?name=...`. `frameRequest` decodes each
segment of the file's address once, refuses a separator inside a segment, and
builds the query with `URLSearchParams`. It drops the page's own query, so the
page cannot add a second `name`. The service checks the capability and version
as it does for any frame route, reads exactly one `name`, checks it with
`ledger.valid_path`, and serves the file as the path route does. The service
answers a `HEAD` on any frame route with the status and headers of a `GET` and
no body, so a page's `HEAD` reaches both routes alike.
[`artifact-file-selectors.json`](../test/fixtures/artifact-file-selectors.json)
fixes what the browser sends and the methods each read answers. The web client's
test, the helper's
[`frame_selectors.rs`](../native/iroh/src/frame_selectors.rs), and
[`artifacts_test.py`](../e2e/artifacts_test.py) each read it.
[`artifact-frame.test.mjs`](../web/scripts/artifact-frame.test.mjs) pins this
rule with examples and with a property test. Do not widen `frameRequest` without
a test that shows the wider rule still keeps the page inside its own artifact.

The following do not work on this path:

- A relative address set through a style property at run time, such as
  `element.style.backgroundImage = 'url(./x.png)'`.
- Navigation that a script starts, such as `location = './two.html'` or
  `window.open('./two.html')`, and a form that submits to an artifact file.
- A synchronous `XMLHttpRequest`.
- An import whose specifier is computed, such as `import(name)`, and a dynamic
  import in a classic script.
- A cycle among modules first loaded after the page was written, for example by
  a module script added later. Some browsers take only one import map, so such
  modules name blob URLs directly, and the import that closes the cycle fails to
  load.
- An import map scope for the artifact's own folders, and an import map entry
  that maps a prefix to one of its folders.
- `import.meta.url`, which is a blob URL.
- The **open in a browser tab** action, which a paired browser does not show.
  See [`ArtifactTab.svelte`](../web/src/lib/ArtifactTab.svelte).

A site that ignores the `/artifact-frame/` header rule but sends the site-wide
one serves pairing and the workspace, and only artifact previews stay blocked.
[Deploy the static site](web.md#deploy-the-static-site) describes each host's
behavior.

Two manual checks cover this path.
[`probe.mjs`](../test/manual/artifact-frame/probe.mjs) loads the built document
under the site's headers with a table of files in place of the daemon. Its
server imitates Cloudflare Pages, which moves an address before it applies
`_headers`. The probe follows each host's redirects from every address of the
document and checks the headers at the final address. It passes in Chromium,
Firefox, and WebKit. Set `BROWSER` to pick one.
[`paired_test.py`](../test/manual/artifact-frame/paired_test.py) makes a real
artifact on a real daemon, pairs headless Chrome over the real relay, and opens
the artifact. Its header says how to run it.

## Waiting for versions

[`waiting`](../extensions/artifacts/src/albedo_ext_artifacts/waiting.gleam) owns
the artifact wait policy. Latest-version requests register before re-reading the
version, wait up to 25 seconds if it has not advanced, then read storage again.
Saving and deleting publish only after the ledger operation commits. Keep
version and storage decisions in the artifact extension.

The typed
[`albedo_process/subscriptions`](../packages/albedo_process/src/albedo_process/subscriptions.gleam)
capability supplies one-shot wakeups in the stable `artifacts` namespace, keyed
by artifact ID. It carries no version or event history. Multiple requests can
wait on the same key. Each call admits one subscription without a global cap, so
callers must bound concurrent requests. Registration returns only after the
subscription is visible to publishers.

The native notifier monitors the subscribing process and removes its registry
entry on owner death. `wait` explicitly closes on wake or timeout. `close` waits
for notifier exit and drains its wake before returning, including when a publish
races the timeout. Close immediately when the version read settles the request.
Handles belong to their creating process and must not be transferred. The daemon
observation bus and the `invalidate` callbacks do not implement this keyed wait
contract. Follow the shared [commit and lifetime rules](contributing.md) when
adding callers.

## Clients

The [terminal client](../cli/internal/tui/artifact.go) presents artifacts to the
user. `artifacts.url` requires a running albedo web process and returns a URL
for a version or the latest version. See the
[Python binding](../python/albedo_plugins/artifacts.py). Artifacts differ from
workspace [files](files.md): saving one uploads content into the artifact store.
Files attached to a chat message are not artifacts. They are saved beside pastes
and expire by age. See
[saved pastes and uploads](kernel-state.md#saved-pastes-and-uploads).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Files extension](files.md)
- [Web client](web.md)
