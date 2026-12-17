# Albedo web client

The web client provides a Svelte browser interface for sessions, settings,
artifacts, and extension resources. These files and scripts implement the
client:

- [`src/App.svelte`](src/App.svelte) owns the application view.
- [`api/client.ts`](src/lib/api/client.ts) and the domain modules under
  [`api/index.ts`](src/lib/api/index.ts) call the same-origin `/api` proxy.
- [`stream.ts`](src/lib/api/stream.ts) follows session events.
- [`albedo web`](../cli/internal/webui/server.go) serves the built client and
  forwards requests to the daemon.
- [`package.json`](package.json) defines `npm --prefix web run build` and
  `npm --prefix web run check` for runs from the repository root.
- `npm --prefix web run generate` derives TypeScript wire types from
  [OpenAPI](../docs/openapi.yaml), while `generate:check` checks that the
  generated files match.

See [the web reference](../robot-docs/web.md).
