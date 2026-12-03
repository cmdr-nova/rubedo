# Models catalog

The models extension supplies model metadata to the harness. Provider extensions
can also supply model lists and metadata. Authentication and profile selection
are described in [model authentication](auth.md).

## Cache

The
[models extension](../extensions/models/src/albedo_ext_models/extension.gleam)
declares the catalog's settings, model catalog and key environment, and the
shared library
[`albedo_models_dev`](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
implements them, so provider extensions call the same catalogue
([shared extension libraries](extensions.md#shared-extension-libraries)). It
stores the catalog as `models.json` in the Albedo home. Its default URL is
`https://models.dev/api.json`, and its default refresh interval is 24 hours. A
refresh runs in the background when the cache is missing or old. A failed fetch
keeps the previous cache. `refreshHours` set to zero disables that automatic
fetch. An explicit reload reports fetch errors.

The typed
[catalog projection](../packages/albedo_models_dev/src/albedo_models_dev/catalog.gleam)
decodes provider and model metadata and trims fetched catalogs to the fields
lookup uses. The
[catalog cache](../packages/albedo_models_dev/src/albedo_models_dev/catalog_cache.gleam)
owns isolated parsing, the persisted index, and publication of the provider and
model maps together. It parses one file revision once. A revision is the file's
size and modification time from
[`albedo_file/revision`](../packages/albedo_file/src/albedo_file/revision.gleam).
One caller parses a revision while the others wait on the catalog's
[`albedo_file`](../packages/albedo_file/src/albedo_file.gleam) path lock. The
maps are shared through
[`albedo_process/pinned`](../packages/albedo_process/src/albedo_process/pinned.gleam)
without copying them. The index is saved beside the catalog as
`models.json.index` in version 4. A version 3 index from an earlier daemon is
still read, and the next parse writes version 4. The fetch goes through
[`sdk/cached_fetch`](../packages/albedo_sdk/src/albedo_sdk/cached_fetch.gleam).
The
[catalogue module](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
bounds fetched catalogs at 32 MiB and answers lookups and listings from those
maps. Legacy untrimmed files are rewritten on first parse while preserving their
modification time. The catalog is external data, not a guarantee of a provider's
current offerings.

## Lookup

[`catalog.select`](../packages/albedo_models_dev/src/albedo_models_dev/catalog.gleam)
uses the endpoint host to select a provider when possible. `chatgpt.com` selects
the OpenAI catalog identity. Without an attributed match, it uses the smallest
known context limit, reports an output limit only when known limits agree, and
intersects reported modalities and efforts. `select_provider` instead requires
the named provider.

[`extension.model_info`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
asks the catalog of the provider extension that serves the model first, then the
other enabled catalogs in load order, so a generic catalog never answers for a
model its provider describes. It applies a matching `context` entry of the
[model facts](model-facts.md) to each catalog answer as its default window
([context windows](model-facts.md#context-windows)). Every lookup names that
provider: the model picker, `/compact-at`, and `runtime.upstream`, which keeps
its answer on the upstream as `model_info`. Compaction weighs that bound answer
and the upstream's image limits and does not look the model up again.

When a model is missing, the
[catalogue lookup](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
can infer low, medium, and high reasoning efforts from certain model names. That
fallback does not supply catalog limits. When no catalog answers, a matching
model fact can still supply the default context window. Without either source,
the window stays unknown unless the user sets a compaction window.

## Display names

[`ModelInfo`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) carries an
optional `display_name` separately from the request's model ID. The
[model resource](../apps/albedo/src/albedo/http/http_resources.gleam) returns it
as `label`, falling back to the ID for absent or blank names. Names are
presentation only, and clients send the original ID when selecting or invoking a
model.

The Codex and Claude catalogs retain upstream `display_name`, and Antigravity
retains its discovered name after stripping trailing variant effort suffixes
such as `(High)` or `(XHigh)`. The models.dev projection keeps each model's
`name` through trimming and index reloads. Unattributed lookup uses a name only
when the reported nonempty names agree. Older caches without names still work.

## Reasoning defaults

[`ModelInfo`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) stores
supported reasoning levels and the optional `default_effort` separately, both as
`types.Effort`. Each catalog reads its provider's names into that type at its
own edge and leaves out a name albedo has no level for (Antigravity's
`extra-low` tier is `minimal`). An ordered list of supported levels does not
establish a provider default. The
[model resource](../apps/albedo/src/albedo/http/http_resources.gleam) exposes
both facts to clients. A null default means that Albedo does not know the level.

The [Codex catalog](../extensions/codex/src/albedo_ext_codex/catalog.gleam)
retains the backend's `default_reasoning_level` as `default_effort` in its
cache. It accepts that default only when it is a supported requestable level.
Old caches without the field remain readable. The model's `ModelInfo` does not
use it. See the Albedo default below. Other catalogs can leave the default
unknown rather than guess from the model name or effort order.

The [runtime resolver](../apps/albedo/src/albedo/runtime.gleam) converts saved
reasoning choices before constructing the provider context:

- `inherit` follows the profile's explicit effort when configured. Otherwise it
  follows the model default.
- `default` follows the model default even when the profile specifies a level.
- A supported level such as `high` is an explicit override.

The Claude, Codex and Antigravity (Gemini) catalogs replace the provider's
default with Albedo's: `high`, or the level the model takes nearest it, from
[`extension.albedo_default_effort`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).
They report it with `default_effort_source` set to `albedo`
(`extension.with_albedo_default`). A model listing no levels keeps its default
unknown. An Antigravity id that names its tier, such as `-xhigh`, keeps that
tier as its default. Antigravity still resolves an id naming no tier to its
medium-preferring wire variant (`extension.default_effort`), where the effort
reaches Gemini as its thinking level and picks Claude's variant.
Provider-advertised defaults use `provider`.

A known model default becomes the request's effort. An unknown default omits the
effort control so the provider decides. The reserved choices do not reach
provider request encoders. Catalog reads remain local and do not send inference
requests. Clients must preserve the choice across model switches rather than
replace it with their own preferred level.

## Request effort

A request carries a typed effort,
[`types.Effort`](../packages/albedo_model/src/albedo_model.gleam): `none`,
`minimal`, `low`, `medium`, `high`, `xhigh` or `max`, or no effort at all. Saved
session and profile choices stay strings, `inherit`, `default` or a level name.
Session configuration, child and peer creation, profile settings and the proxy
parse a level name with `types.parse_effort` when it arrives and refuse one it
does not name. `runtime.resolve_effort` turns the saved choice into the turn's
effort. It reads the profile, the model's levels, and the catalog, and leaves
the decision to the pure `runtime.decide_effort`, which reads those only when
the choice needs them.

A provider sends the effort a request asks for when the model takes it, and
otherwise applies its own rule with what its catalog knows about the model.
Nothing outside the provider reads a model's effort list to choose a request's
effort.

- Claude, Codex, the OpenAI-compatible provider, GitHub Copilot, OpenCode Go and
  Zen, Mistral, Perplexity and Bedrock Messages use
  `extension.within_listed_efforts` with their catalog's entry for the model:
  the highest listed level below the one asked for, else the lowest above it,
  never stepping down to `none`, and no effort for a model listed without
  efforts or not listed at all (`types.nearest_effort`).
- Bedrock Converse applies the same rule to its verified levels, and sends no
  reasoning fields for a model without a verified mapping.
- The Anthropic gateway applies it to `thinking.supported_efforts`.
- Vertex and Google AI Studio map every level onto a budgeted Gemini model's
  budgets, none and minimal turning thinking off where the model allows it, and
  to the nearest named level for a model that takes levels. A model the shared
  Gemini table does not know gets no thinking control.
- Antigravity picks the nearest of the variant tiers the model lists, and takes
  the level as asked for a model listing none.

A summarizer request of its own (`loop.separate`: lcm leaves and merges,
persistent-agent consolidation, rolling and rewind summaries) asks for `medium`.
Replayed summaries and the persistent-agent memory request keep the turn's
effort, because they read the turn's cached prefix. A generated title asks for
`none`, which a provider sends as the lowest level the model takes. The request
ledger records the effort a request asked for.

New sessions save `inherit` when effort is omitted or null. Existing saved
levels remain explicit overrides. Existing null choices retain their legacy
omission behavior. Codex's legacy null choice still sends `medium`, matching its
earlier encoder. See
[session settings](settings.md#session-configuration-and-catalog) for the
persistence and validation owners.

The clients annotate the actual default level in their reasoning menus. They
show a provider-default entry only when its level is unknown. They display the
effective level separately from its source: the profile, the model default, or
an Albedo fallback. When a profile overrides effort, a separate advanced action
switches between that profile and the model default. Normal model and reasoning
selections affect only the current session. Saving profile defaults requires a
separate explicit action. Do not expose `inherit` and `default` as competing
effort levels. See the [terminal controls](tui.md#reasoning-controls) and
[web controls](web.md#reasoning-controls).

## Profile effort and replay rules

A provider extension can override catalog facts for its own saved profiles
through `ProfileModelPlugin`. Core asks the installed extension that the profile
names, enabled or not:

- [`runtime.profile_effort_override`](../apps/albedo/src/albedo/runtime.gleam)
  uses its `efforts` in place of the catalog's list. The model resource and
  session effort validation both read it.
- [`session_configure`](../apps/albedo/src/albedo/session/session_configure.gleam)
  calls its `replay` with the latest projected history before it queues or
  applies a model switch.

The
[Bedrock extension](../extensions/bedrock/src/albedo_ext_bedrock/extension.gleam)
is the only contributor. A saved Converse profile answers its verified effort
controls, and `Some([])` for an unknown model. A Messages profile keeps the
catalog's efforts. Any other or unreadable `api` value answers `Some([])`. A
Converse profile refuses a switch when history holds native blocks that only
their origin model can replay. See the
[contract](plugins.md#provider-account-and-profile-contributions).

## Model lists

[`model_lists`](../packages/albedo_sdk/src/albedo_sdk/model_lists.gleam) exposes
`ids`, `refetch`, `saved`, and `ready` for provider-specific lists.
`ModelCatalog.list` receives the runtime's key environment as its third
argument. A remote listing that discovers an environment key passes it on, and
other catalogs ignore it. Its cache stores lists separately from the general
catalog, in the `albedo_model_lists` registry table and
`$ALBEDO_HOME/model-lists`, and applies success and failure expiry periods.
Consumers must handle a missing or unavailable list. The
[proxy](../extensions/proxy/README.md) uses profile and catalog information when
it lists models.

The custom `anthropic-api` provider keeps its own model-list namespace, separate
from Claude's catalog and credentials. Model metadata still comes from the
Anthropic catalog.

The custom `anthropic-api` provider lists models from its configured API root's
`/models` route. The list contains every sorted, unique ID the route returns,
not model limits or thinking capabilities, because the Anthropic catalog
supplies those facts for Claude models, prefixed aliases included. The selected
ID remains the request's model ID. See
[custom Anthropic gateways](auth.md#custom-anthropic-gateways) for credentials.

The
[`Google AI Studio catalog`](../extensions/google_ai_studio/src/albedo_ext_google_ai_studio/catalog.gleam)
lists `<API root>/models` with an endpoint-compatible API key and does not
follow redirects. It follows `nextPageToken` for up to five pages. A repeated
token or a continuation beyond the page limit fails the fetch. The catalog keeps
entries that list `generateContent` in `supportedGenerationMethods` and returns
sorted, unique IDs without the `models/` resource prefix. Model metadata and the
fallback list come from models.dev's `google` namespace. A metadata lookup
without an endpoint falls back to the shared catalogs. Discovery does not
establish session affinity.

The
[discovery key policy](../extensions/google_ai_studio/src/albedo_ext_google_ai_studio/accounts.gleam)
uses environment keys only at Google's native API root. A custom endpoint needs
a key saved to that endpoint or an inline key on a matching profile. See the
[extension README](../extensions/google_ai_studio/README.md) for setup.

OpenAI-compatible lists share
[`model_lists.fetch`](../packages/albedo_sdk/src/albedo_sdk/model_lists.gleam),
which reads `<endpoint>/models` through `sdk/http` on the caller's route, and
[`catalog.ids`](../packages/albedo_openai/src/albedo_openai/catalog.gleam) for
sorted, unique IDs. Providers retain eligibility, credential precedence,
headers, timeouts, and HTTP status policy.

The generic
[OpenAI-compatible extension](../extensions/openai/src/albedo_ext_openai/extension.gleam)
also keeps the `architecture.input_modalities` each listed model reports (read
by
[`catalog.input_modalities`](../packages/albedo_openai/src/albedo_openai/catalog.gleam))
in `openai-modalities-<hash>.json` per endpoint, and its catalog lookup answers
with them, completed from models.dev. A model that reports only text input then
gets its images projected out instead of sent to a server that would refuse
them. A model reads audio or video clips only when its modalities list `audio`
or `video` (see [audio and video input](media.md)). Each successful refresh
replaces the saved input modalities for that endpoint. An omitted field falls
back to the usual catalog lookup. The extension's picker keeps a model that
reports `architecture.output_modalities` (read by `catalog.output_modalities`)
when it lists `text`, and hides one that does not. Only a listed model without
that field is judged by its ID's name. The
[ordinary HTTP client](../packages/albedo_sdk/src/albedo_sdk/http.gleam)
preserves response headers for conditional catalog requests. Mixed-credential
catalog reads do not establish model-session affinity.

The
[GitHub Copilot catalog](../extensions/github_copilot/src/albedo_ext_github_copilot/catalog.gleam)
keeps the `supported_endpoints` of each model its `/models` fetch lists in
`github-copilot-endpoints-<hash>.json` per API endpoint. Each session's
connection carries them, and the
[wire](../extensions/github_copilot/src/albedo_ext_github_copilot/wire.gleam)
sends a model to Chat Completions, Responses or Messages by what the list names.
A model listed on several endpoints keeps the route its family usually takes
when that is among them. Before a list has been fetched, or for a model it does
not name, the family decides.

For the same endpoint it writes `github-copilot-facts-<hash>.json`: each row's
window, output limit and reasoning levels, which overrule models.dev's (the
shared catalog lags the seat) and describe a model models.dev has no row for. A
rejected model list preserves the previous facts and endpoints. Without them a
model has no window to compact against, and a session inheriting its profile's
level is refused (clients report the model as not accepted).

Copilot ignores blank model IDs. When a hidden row and a selectable row share an
ID after trimming whitespace and folding case, only selectable rows supply that
model's facts and routes.

Codex reads `codex-models.json` from the correctly encoded home path. If that
file is absent, it checks the legacy path that treated UTF-8 bytes as Unicode
codepoints and validates the cache before copying its bytes to the canonical
path. An unreadable canonical file does not trigger the fallback. The
[Codex catalog](../extensions/codex/src/albedo_ext_codex/catalog.gleam) owns
this migration.

The file keeps one list per ChatGPT account, by the backend's account id, and
keeps the list of an account that signed out. Codex offers the models of the
accounts saved in `creds.json` only, so signing the last one out empties the
list, and [removes the setup](auth.md#accounts) that offered it. A lookup still
reads every cached list, for a session already on one of those models.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Model authentication](auth.md)
- [Model facts](model-facts.md)
- [Compaction](compaction.md)
- [Image generation](../extensions/imagegen/README.md): driver selection and
  image model settings.
