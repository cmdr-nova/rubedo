# albedo_ext_mcp

`albedo_ext_mcp` opens session-owned MCP connections for configured servers and
servers supplied by an editor.

- [`configured_extension`, `editor_extension`](src/albedo_ext_mcp.gleam) return
  the extension declarations.
- [`extension.gleam`](src/albedo_ext_mcp/extension.gleam) registers `mcp`
  settings, server validation, sign-in resolution, and owned connection
  preparation. `editor_extension` contributes the editor overlay separately.
- The [Python binding](../../python/albedo_plugins/mcp.py) exposes `mcp.tools`,
  `search`, `describe`, and `call`, plus discovered server bindings.
- Configured and editor connections use separate host routes and share the
  Python binding.

See [the mcp reference](../../robot-docs/mcp.md).
