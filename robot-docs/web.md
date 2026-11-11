# Web client

The Svelte client in [`web/`](../web/src/App.svelte) uses the daemon through the
local web server. It shares session behavior with the [terminal client](tui.md).

## Server and authentication

[`albedo web`](../cli/internal/cli/web.go) starts or connects to the web server.
[`webui.Server`](../cli/internal/webui/server.go) serves the built client and
uses a launch key to sign a browser in with an HTTP-only, same-site cookie.
`--new-link` rotates the key. The server checks the request host and checks the
origin of API requests.

The browser calls `/api`. The server removes that prefix, strips browser
credentials and origin headers, and adds the daemon bearer token before
forwarding. The daemon token is not sent to the browser. A page script with the
web cookie can still make API requests, so the server's content security policy
and the client's handling of untrusted transcript content are security
boundaries.

## Streams and artifacts

[`stream.ts`](../web/src/lib/stream.ts) manages session event follows. The
client also renders artifacts, which have a separate `/frame/` path in
[`Server.ServeHTTP`](../cli/internal/webui/server.go). The frame handler applies
sandbox headers and forwards artifact requests separately from authenticated
`/api` requests. See [artifacts](artifacts.md) for their execution boundary.

## Settings

[`Settings.svelte`](../web/src/lib/Settings.svelte) owns the settings interface.
Its sections include [web search](web-search.md), [webhooks](webhooks.md), and
[Discord](discord.md). Their services enforce the corresponding daemon-side
rules. A client view is not an authorization boundary.

The [HTTP API behavior guide](../docs/http-api-design.md) defines the browser
client's ordering and recovery obligations. [OpenAPI](../docs/openapi.yaml) owns
its wire shapes.

## Manual web review

Use the [UI review kit](../test/manual/ux/README.md) for seeded browser reviews,
scenario helpers, evidence capture, and private-resource cleanup. These manual
checks are separate from the automated gate.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Terminal client](tui.md)
- [Artifacts](artifacts.md)
