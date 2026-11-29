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

The page that `albedo web` serves loads an artifact from the gateway's `/frame/`
route. [`Server.ServeHTTP`](../cli/internal/webui/server.go) sends a sandbox
`Content-Security-Policy` header on that route. The sandbox gives the artifact's
document an origin of its own.

A paired browser has no gateway and no `/frame/` route to load. A static site
cannot add one. The app therefore frames the static file
[`/artifact-frame.html`](../web/public/artifact-frame.html) with the `sandbox`
attribute. See
[`ArtifactView.svelte`](../web/src/lib/views/ArtifactView.svelte). The site also
sends a sandbox `Content-Security-Policy` for that path. Read the header rule in
[Deploy the static site](web.md#deploy-the-static-site). Either sandbox alone
gives the document an origin of its own, away from the app's key and data. The
framed document checks that its origin is `null` and does nothing when the check
fails.

The app answers that document's requests itself.
[`serveFrame`](../web/src/lib/artifact-frame.ts) takes each request over a
message port, fetches the file through the paired connection, and posts the
bytes back. The framed document then writes the artifact's page into itself. It
swaps the file references it can see in the parsed page for blob URLs. It also
replaces `fetch` so the page's own requests for its files, and the bridge's
saves, go back through the port.

`frameRequest` in [`artifact-frame.ts`](../web/src/lib/artifact-frame.ts)
decides what the page may reach. The page stays untrusted. The function admits a
`GET` or a `HEAD` for a file under the artifact's own `/frame/{id}.{key}/` root.
It admits a `POST` only to that artifact's `.albedo/state` and `.albedo/errors`
paths. It refuses a path with a dot segment, a backslash, an empty middle
segment, or an escaped dot, slash, or backslash. Everything else gets a refusal,
and an admitted request maps to `/api/extensions/artifacts` plus the frame path.
[`artifact-frame.test.mjs`](../web/scripts/artifact-frame.test.mjs) pins this
rule with examples and with a property test. Do not widen `frameRequest` without
a test that shows the wider rule still keeps the page inside its own artifact.

Four kinds of reference do not load on this path. A reference the page builds
while it runs does not load. An example is `img.src = './x.png'`. A relative
`import` inside a module script does not load. `XMLHttpRequest` does not load,
because the framed document replaces only `fetch`. A `srcset` reference does not
load, because the document swaps only the attributes it lists. The **open in a
browser tab** action does not appear in a paired browser. See
[`ArtifactTab.svelte`](../web/src/lib/ArtifactTab.svelte). A site that ignores
the `/artifact-frame.html` header rule serves pairing and the workspace, and
only artifact previews stay blocked. The paired preview path has had testing
only in Chrome. The manual check is
[`test/manual/artifact-frame/probe.mjs`](../test/manual/artifact-frame/probe.mjs).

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
