# Model facts

Albedo keeps facts about models that the catalogs lack in one table,
`model-facts.json`. Each entry matches requests by provider extension, endpoint
host, and model, and carries one or more sections:

- `cache` holds the prompt-cache lifetime and prices, read by
  [`cache_ttl`](../packages/albedo_sdk/src/albedo_sdk/cache_ttl.gleam). See
  [Prompt cache TTL table](cache-ttl.md).
- `context` holds a default context window, read by
  [`context_limits`](../packages/albedo_sdk/src/albedo_sdk/context_limits.gleam).
  See [context windows](#context-windows).
- `media` holds the copies a model receives of a long clip, the fastest frame
  rate it samples, what a clip costs, and how many pictures a request may carry,
  read by
  [`media_facts`](../packages/albedo_sdk/src/albedo_sdk/media_facts.gleam). See
  [copies a model takes in](media.md#copies-a-model-takes-in).
- `chat` (Rubedo) holds `tools`, read by
  [`chat_mode`](../packages/albedo_sdk/src/albedo_sdk/chat_mode.gleam). See
  [chat-only models](#chat-only-models).

[`model_facts`](../packages/albedo_sdk/src/albedo_sdk/model_facts.gleam) owns
the layers, the merge, matching, and the remote copy. Each section's module owns
its decoder and what its values mean. The shipped data is
[`priv/model-facts.json`](../apps/albedo/priv/model-facts.json).

## Entries

An entry has an `id`, an optional `match`, an optional `note`, provenance, and
its sections. Provenance consists of `evidence` (`documented`, `measured`,
`implemented`, `folklore`, or `unknown`, which is the default), `source`, and
`checked`. Because the sections of one entry share that provenance, put facts
with different sources in separate entries.

`match` can restrict `extension`, `host`, and `model`, each as a pattern or a
list of patterns. A pattern matches case-insensitively, with `*` matching any
run of characters, and an absent field matches anything.
`model_facts.matches_glob` performs the matching.

A lookup takes the first entry in table order that matches and carries the
section it wants. An entry with only a `context` section never shadows a `cache`
entry below it. Within `media`, a section that holds only `maxImages` never
shadows the fidelity of an entry below it, and one without `maxImages` never
shadows a count below it. List specific entries before general ones. An entry
whose section fails to decode is reported on standard error and left out of that
section's lookups.

## Layers

`model_facts` reads these files and merges them by `id`, with later layers
winning:

1. `default` reads the shipped `priv/model-facts.json`.
2. `remote` reads `$ALBEDO_HOME/model-facts-remote.json`, fetched from a URL.
3. `cache-ttl` reads `$ALBEDO_HOME/cache-ttl.json`, the cache override from
   before this table.
4. `context-limits` reads `$ALBEDO_HOME/context-limits.json`, the context
   override from before this table.
5. `local` reads `$ALBEDO_HOME/model-facts.json`.

A later entry replaces an entry with the same ID whole, in place, so an override
repeats every section it keeps. New IDs go before every entry of earlier layers.
Entries merge before their sections decode, so an invalid override still shadows
the entry it replaces. Duplicate IDs invalidate a layer.

An entry with no section that has a top-level `policy` is read as a `cache`
section using the fields `cache-ttl.json` used, and one with a top-level
`contextTokens` is read as a `context` section. Existing `cache-ttl.json` and
`context-limits.json` files, and remote URLs that serve the old cache table,
keep working without edits. Write new entries in sections. A daemon from before
this table ignores `model-facts.json` and reads only the old files.

[`layered_table`](../packages/albedo_sdk/src/albedo_sdk/layered_table.gleam)
reads each layer. Files are limited to 1 MiB. Each section keeps its own parsed
layers and decoded table, cached by file size and modification time. A malformed
revision keeps the layer's last good entries and reports an error. Transient
read errors are retried. A missing layer other than `default` contributes no
entries and no error.

## Remote copy

The `modelFacts` section of extension settings names the remote source. `url`
defaults to `priv/model-facts.json` on the repository's main branch, and `null`
disables fetching. `refreshHours` defaults to 24, and zero disables background
refreshes. When `modelFacts` is absent or `null`, the `cacheTtl` section from
before this table is read in its place with the same fields, and a URL it names
that serves the old cache table still works.

Reading the cache section (`cache_ttl.table`) or a model's media facts
(`media_facts.lookup`) starts a background refresh of a stale copy. Context
lookups do not, since every catalog answer makes one. `model_facts.reload` (run
by `/reload`) fetches the copy immediately and reports any failure. A failed
fetch keeps the previous copy. A fetched body is committed only when it is valid
JSON that passes the layer check, and a successful replacement invalidates every
section's caches even if the file revision appears unchanged.
[`sdk/cached_fetch`](../packages/albedo_sdk/src/albedo_sdk/cached_fetch.gleam)
performs the fetch.

## Context windows

A `context` section has `tokens`, a window from 1 to 100,000,000:

```json
{ "id": "fixture-cap", "match": { "model": "fixture" }, "context": { "tokens": 100000 } }
```

[`extension.model_info`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
uses the first matching context entry as the model's default window. For a model
absent from every catalog, the lookup matches the serving extension, endpoint
host, and requested model ID. A matching entry supplies the window without
inventing an output limit or input modalities. Its source includes
`context-limits (<id>)`. When the catalog's window is larger, it becomes
`max_context_tokens`, so `/raise-cap` and the model picker can still raise the
cap to the provider's ceiling. The shipped table has no context entries.

To declare a private model's window for every session on its endpoint, add an
entry to `$ALBEDO_HOME/model-facts.json` on the daemon host:

```json
{
  "version": 1,
  "entries": [
    {
      "id": "gateway-local-chat",
      "match": { "extension": "openai", "host": "gateway.example", "model": "local-chat" },
      "context": { "tokens": 262144 }
    }
  ]
}
```

Run `/compact-at` without an argument to inspect the effective window. In the
[TUI model picker](../cli/internal/tui/screens/pickers/model/picker.go), Ctrl+E
sets a compaction window across profiles using that model ID. It also works when
the model has no known window. An empty field clears the saved choice. A numeric
`/compact-at` overrides the window for just the current session, and the model
may set it too, mid-turn, with the same parsing and bounds.

## Related pages

- [All topics](README.md)
- [Prompt cache TTL table](cache-ttl.md)
- [Audio and video input](media.md)
- [Models](models.md)
- [Change guidance](contributing.md)

## Chat-only models

An entry whose `chat` section says `"tools": false` makes its model chat-only.
Rubedo added this for small local models that cannot drive the python tool and
read every prompt token on a CPU, such as a public companion persona served by
Ollama. A request to a matched model carries the session's persona main prompt
(or the base instructions without a persona), its memory notes and the
conversation. It leaves out the tool definitions, the tool and binding
instructions and the extension context, and it does not keep a pinned prompt.
Without the daemon restriction below, switching the session to another model
brings the tools back on the next request. A session on a chat-only model also
skips its automatic title request
([generated titles](sessions.md#generated-titles)).

### Daemon model-tool restriction

Start a separate daemon with `RUBEDO_MODEL_TOOLS_OFF` present in its environment
to enforce the chat-only request policy across model and provider selections in
the native model loop. Even an empty value enables the restriction; unset the
variable to restore the ordinary model-facts behavior. Automatic title requests
are skipped under this policy. Independently of the setting, the model loop
refuses provider-emitted tool calls when the actual request advertised no tools,
without invoking the tool dispatcher or replaying the unmatched call. Reported
usage is still recorded.

This is a model-call restriction, not a sandbox or a session authorization
boundary. Hooks, installed extensions, authenticated daemon API callers, ACP
agent profiles, existing context, and provider retention are not disabled by it.
A guest daemon still needs an isolated home, workspaces, credentials,
extensions, network policy, and a restricted authenticated broker. Do not enable
the setting on a privileged companion daemon that needs tools.

### Permanently restricted daemon home

Set `RUBEDO_RESTRICTED_HOME_INIT` only when initializing a fresh dedicated
daemon home. A durable marker is created under the home lock and subsequent
starts enforce the restriction without that variable. Existing session databases
cannot be retroactively sealed by this option. The sealed home admits only basic
text-session routes and refuses tool dispatch, external agents, transfers, shell
routes and non-text input. Use an authenticated, restricted local broker,
private home and OS-level isolation; hooks, extensions and provider
configuration remain trusted deployment inputs. Never reuse a privileged home,
expose the daemon directly or downgrade a sealed home to a binary that does not
enforce its marker. Mixed privileged and restricted sessions within one home are
not supported.

The request path knows the endpoint and the model but not the extension that
serves them, so a `chat` entry matches on `host` and `model` only. An entry that
names an `extension` never matches.

```json
{
  "id": "shana-public-chat",
  "match": { "model": "shana-public" },
  "chat": { "tools": false }
}
```
