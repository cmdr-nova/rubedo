# Albedo web client

The web client provides a Svelte browser interface for sessions, settings,
artifacts, and extension resources.

- [`src/App.svelte`](src/App.svelte) owns the application view.
  [`api.ts`](src/lib/api.ts) calls the same-origin `/api` proxy, and
  [`stream.ts`](src/lib/stream.ts) follows session events.
- [`albedo web`](../cli/internal/webui/server.go) serves the built client and
  forwards requests to the daemon.
- [`package.json`](package.json) defines `npm --prefix web run build` and
  `npm --prefix web run check` from the repository root.
- `npm --prefix web run generate` derives TypeScript wire types from
  [OpenAPI](../docs/openapi.yaml). `generate:check` checks that they match.

See [the web reference](../robot-docs/web.md).
