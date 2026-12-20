# Stats and wrapped

`GET /stats` reports what a daemon remembers doing, for a calendar year of the
client's or for all time. `GET /wrapped` serves the yearly recap built from the
same report plus a kaomoji count, and `PUT` and `DELETE /wrapped/{year}/seen`
record whether the person has been shown it. The routes need capability
`stats: 1`. The [OpenAPI contract](../docs/openapi.yaml) owns the fields and
bounds. The daemon returns facts only, and each client writes its own words
around them.

## Owners

- [`usage/stats.gleam`](../apps/albedo/src/albedo/usage/stats.gleam) builds the
  report from the hourly counts, the session and family rows, and the
  extensions' stats contributions.
- [`usage/wrapped.gleam`](../apps/albedo/src/albedo/usage/wrapped.gleam) keeps
  the yearly snapshot, its background job, and the seen flag.
- [`usage/kaomoji.gleam`](../apps/albedo/src/albedo/usage/kaomoji.gleam)
  recognises kaomoji in assistant text and tallies them.
- [`migrations/stats_hours.gleam`](../apps/albedo/src/albedo/storage/migrations/stats_hours.gleam)
  backfills the hourly counts once and installs the triggers that keep them.
- [`http_resources.gleam`](../apps/albedo/src/albedo/http/http_resources.gleam)
  parses the parameters and encodes the generated `albedo_wire` records.

## Hourly counts

A report never reads the transcript. It reads `stats_hours`, one row per UTC
hour, kind and name, which triggers keep as rows are written. The `stats_hours`
migration fills it from the existing rows and installs the triggers in one
transaction. The triggers' presence marks it done.

| Kind      | Name      | Counted from                                                 |
| --------- | --------- | ------------------------------------------------------------ |
| `typed`   |           | a `said` transcript row with no `shown` text                 |
| `stop`    |           | the note that says the user stopped a response               |
| `thought` |           | the row's `thought_ms`, summed                               |
| `turn`    |           | an `input_turns` row, at its start                           |
| `ended`   | its state | an `input_turns` row leaving `running`, or inserted finished |
| `cell`    |           | a `cells` row                                                |
| `tool`    | its name  | a `transcript_calls` row, at its transcript row's time       |
| `session` | its `cwd` | a `sessions` row, at `created_at`                            |

A row counts where its session was worked in on this daemon:

- Rows of a session in the `importing` stage do not count, as in
  [`usage_hours`](provider-requests.md). Activating the import later does not
  count them either.
- A transcript row older than its session's `created_at` does not count. A fork
  or a rewind's archive copies earlier rows into a new session with their old
  times, and those rows were already counted in the source.
- `typed` and `stop` count only in sessions without a `session_family` row, so
  agent tasks, letters, notes and scheduled prompts are not the person's
  messages.

Like `usage_hours`, deleting a session leaves its counts, so a year's report
keeps what was done in it. The backfill dates a session from before `created_at`
by `activity_at` or its first transcript row.

The report reads provider totals and models from `usage_hours`, subagents from
`session_family`, and the longest sessions from `sessions.transcript_count`.
Hours are UTC, so a half-hour zone puts the hour that straddles its midnight in
the earlier day, as `GET /usage` does. Days, the punchcard and streaks follow
`utc_offset_minutes`. A streak counts consecutive days with a turn.

## Tool names

`stats_hours` keeps the name a transcript recorded for each call. The report
renames them with the extensions' `extension.ToolNamesPlugin` contributions and
adds together the counts of recorded names that get one name, before it picks
the most called. The `mcp` extension's
[`stats.tool_names`](../extensions/mcp/src/albedo_ext_mcp/stats.gleam) gives
each configured server's tool the `server/tool` name `mcp.call` takes, such as
`web-extract/web_search`, from the catalogues saved in `mcp_catalogues`. A
recorded name whose hash differs, as after a server was renamed to one that
spells the same, matches by the advertised name without its hash when that names
one tool. Every other name, such as `python`, an editor server's tool or a tool
of a server no longer configured, is reported as recorded.

## Extension facts

An extension reports counts for a window with `extension.StatsPlugin`, whose
`facts` callback receives the extension's storage handle and an
`extension.StatsWindow` and returns `extension.StatsFact` values. Core never
reads the extension's tables. Every installed extension's reader runs, enabled
or not. One that fails is logged and left out. See [plugins](plugins.md).

| Extension    | Facts                                                     |
| ------------ | --------------------------------------------------------- |
| `artifacts`  | `artifacts.created`, `artifacts.versions`                 |
| `checklist`  | `checklist.checked`, among items still kept               |
| `paperclips` | `paperclips.filed`, `paperclips.resolved` by `updated_at` |
| `questions`  | `questions.asked`, through the `albedo_questions` ledger  |

## Wrapped snapshots

`wrapped_snapshots` holds one row per year: the encoded report and kaomoji
tally, the offset they were computed for, and the running job's claim.
`GET /wrapped` answers from it:

1. A job claimed less than six hours ago is running, and the status is
   `computing`.
2. A snapshot for the client's offset made less than a day ago, or made after
   the year ended, is `ready`.
3. A job for that offset that failed less than an hour ago answers `failed`.
4. Otherwise the read claims the job and starts it, and answers `computing` with
   the old snapshot, if any.

The claim is one `INSERT ... ON CONFLICT` on the writer, so concurrent reads
start one job. The job runs at low process priority and registers with
`store.stop_before_close`. It builds the report, then reads every transcript row
in `seq` order, 256 at a time with a 2 ms pause between reads, and decodes the
assistant text of rows of the year that are no older than their session. Tool
results are skipped undecoded by their packed `tool_output` tag. A snapshot that
no longer decodes reads as none and is computed again.

No job survives a restart, so the registry clears every claim at startup. From 1
December in the daemon's local clock, startup and each schedule tick call
`wrapped.prepare`, which reads the current year's state for the daemon's offset
and so keeps its snapshot fresh.

A year is `available` from 1 December in the client's clock, once it has 14 days
with a turn. `wrapped_seen` keeps the first time a client marked it seen. `PUT`
keeps that time and `DELETE` clears it.

## Kaomoji

A kaomoji is a face of at most 24 codepoints between `(` and `)`, their
full-width forms, or `ʕ` and `ʔ`. It holds a face symbol, such as `ω`, `•` or a
combining accent, or is an ASCII eye, mouth and eye like `(^_^)`. Arms and
sparkles written against it on either side belong to it. Text inside Markdown
code, a bracket right after a word, and parentheses holding digits, quotes,
words or Japanese prose are not faces. The
[examples](../apps/albedo/test/albedo/usage/kaomoji_test.gleam) come from a real
home's messages.

## Tests

- [`stats_hours_test`](../apps/albedo/test/albedo/usage/stats_hours_test.gleam)
  compares the counts, part backfilled and part kept by triggers, with a model
  of the rules above.
- [`stats_test`](../apps/albedo/test/albedo/usage/stats_test.gleam) checks the
  year window, days, streaks and punchcard against Erlang's calendar.
- [`wrapped_test`](../apps/albedo/test/albedo/usage/wrapped_test.gleam) covers
  the job, stale offsets, availability and the seen flag.
