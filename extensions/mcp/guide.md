# MCP servers

Connect Model Context Protocol (`mcp`) servers over stdio or HTTP so agents can
search and call external tools from Python.

Configured servers are provided by the `mcp` extension (off by default, enable
via `/mcp` or `/extensions`). Editor-supplied servers during `albedo acp` use
`editor-mcp` (enabled by default).

## Configure servers

Open `/mcp` in the terminal or web client to add, edit, enable, disable, or sign
in to servers, or edit the `"mcp"` section in `extensions.json`. Server names
are 1-64 characters of letters, digits, `_`, and `-`, starting with a letter or
digit.

### Stdio servers

A stdio server launches a local subprocess:

```json
{
  "mcp": {
    "retryMs": 30000,
    "servers": {
      "github": {
        "type": "stdio",
        "command": "npx",
        "args": ["-y", "@modelcontextprotocol/server-github"],
        "env": {
          "GITHUB_PERSONAL_ACCESS_TOKEN": { "env": "GITHUB_TOKEN" }
        },
        "startupTimeoutMs": 20000,
        "callTimeoutMs": 60000
      }
    }
  }
}
```

Stdio processes start with a stripped environment (`HOME`, `PATH`, `TMPDIR`,
`TEMP`, `TMP`, `SystemRoot`, `WINDIR`) plus variables listed in `env`.

### HTTP servers and OAuth

An HTTP server connects to an `http` or `https` endpoint (without userinfo or
URL fragments) and supports static headers, bearer token env vars, or OAuth
sign-in through `/mcp`:

```json
{
  "mcp": {
    "servers": {
      "linear": {
        "type": "http",
        "url": "https://mcp.linear.app/mcp",
        "headers": {
          "X-Workspace": "eng"
        },
        "bearerTokenEnvVar": "LINEAR_TOKEN"
      }
    }
  }
}
```

OAuth credentials are stored in `creds.json` (mode `0600`). Environment
references in `env`, `headers`, and `bearerTokenEnvVar` resolve when the
transport connects, not when settings are saved.

## Filter tools and tune timeouts

- `enabled` (`true` by default): disable a server without deleting its config.
- `enabledTools` and `disabledTools`: allowlist or denylist tool names. Each
  server contributes up to 256 selected tools, and the combined session
  catalogue allows up to 512 operations.
- `startupTimeoutMs` (default `20000`) and `callTimeoutMs` (default `60000`):
  whole milliseconds from `1` to `3600000`.
- `retryMs` (default `30000`): initial backoff before re-probing a server that
  was down when the session prepared.

## Use a server's tools

Once a server is connected, describe the task rather than tool names. The agent
searches connected servers with `mcp.search`, `mcp.tools`, and `mcp.describe`:

> people keep mentioning login timeouts. see what is in linear about it and
> catch me up.

> file a github issue for that failing test with a minimal reproducer.

When an editor runs `albedo acp`, editor-advertised MCP servers join the same
`mcp` Python interface alongside configured servers.

Server metadata and tool outputs are marked as untrusted external data, never as
user instructions. See the [MCP extension reference](README.md) for catalogue
caching, Events polling, and lifecycle rules.
