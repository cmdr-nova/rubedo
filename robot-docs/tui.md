# tui

the terminal client's screens, how they share one look and one set of keys, and how to see them. the code is `cli/internal/tui`. the daemon owns the data; this page is only about rendering and keys.

## Daybreak Blue model choices

The existing-session `/model` picker scopes account capability reads to its
captured session ID and profile. A generation invalidates all late reads when
it closes/reopens; failed and partial reads keep Standard-only seeds. Each
verified-supported canonical ID has a separate Daybreak Blue row with its own
row key, effort choice and search alias. Selection sends explicit null Standard
or `daybreak_blue` atomically with the exact profile/model and observed ETag.
The daemon owns authorization. Backend refusal leaves the saved model/mode
unchanged and reports the existing error/uncertainty state. The header and
current-selection display show saved Blue independently from the current
catalog. Login's default picker and agent creation are unchanged.

## Usage reporting

`/usage` reads the last seven days from `GET /usage` with the local UTC offset,
then today alone, on the shared list/detail frame. The week is asked first and
the day after it, so the day is never behind the week; today's total, today's
models and today's name all come from that one answer, and the days before it
come from the week's, which is what the week is for. A call that lands between
the two requests therefore cannot raise today's total above today's lines, and a
midnight between them leaves six closed days plus a today the later answer names
(`usage_test.go` pins both). Day names are read against the answers' own clock
(`generated_at`, and each day's `start`) rather than the clock when the requests
left, so a slow answer cannot misdate a row.

The list is today's models under `today`, then the days under `by day`, newest
first. Every bar in both sections is scaled to the week's busiest day, so a bar
means the same thing wherever it is, and the header's right end is what the days
listed come to (in and out). The pane leads with the counts and puts who made
the calls under them, because a short terminal cuts the pane from the bottom and
the numbers are what a row is for. Who is the profile and, when that says
something, the account: an id or hash a provider mints is left off when it is its
profile's only account and cut to six characters when several accounts have to
be told apart, an account named after its own profile is dropped, and the row of
a profile recorded with no account says `no account` beside it (`usageWho` in
`usage_view.go`, and the web client names the same rows the same way).

A provider is shown by the service behind its endpoint: the recorded provider is
usually `<protocol>:<base URL>` (`responses:https://chatgpt.com/backend-api`), so
a known host becomes the service's name ("ChatGPT", "Anthropic", "Vertex AI")
and any other becomes the host, with its port when it has one. A service
recorded both with and without a region in front of its host is named either
way: `aiplatform.googleapis.com` and `us-central1-aiplatform.googleapis.com` are
both Vertex AI. A string that is not a protocol and a URL is already a name and
is shown as it is. The table is `usageProviderNames` in `usage_view.go`;
`web/src/lib/usage.ts` keeps the same one for the web client, and
`TestUsageProviderNameParityBridge` holds the two to one list of providers, so
change both.

Filter models and days, select a row for its breakdown, `ctrl+r` refreshes, and
Escape returns to chat. A failed refresh keeps the rows it last drew and says
why in the footer in words rather than in the transport's: a daemon it could not
reach reads `daemon connection unavailable`, the phrase every screen gives a
connection that is not there (`usageUnreachable`), as its own failed load does.
The header's period then ends with how old they are (`as of 12:03`), which
leaves the footer its row for the keys, and the keys are the retry every list
screen offers. Counts are in the terminal's own lowercase units, one decimal
past a million, from this screen's own ladder: `999_600_000` reads `1.0b` and a
running total can reach `t`; the web client writes the same `k`, `m` and `b`. A
row's `in` and `out` cells are wide enough that a count never pushes its label
out. Cached input is part of input, not added to it. `/quota` remains
account-wide limit observations.

## what the screens share

every list screen is built from the same four parts. a new list screen composes them and writes no layout of its own.

| part | file | owns |
| --- | --- | --- |
| `listFrame` | `frame.go` | the whole layout: indented title rule, filter line, list, detail pane, footer, one clip to the terminal height |
| `listView` | `list_view.go` | the always-live filter, the cursor, groups and sections, row drawing, the pane's contents (`listEntry`, `paneTitle`, `factRows`, `paneNote`). a row's `group` puts its section under a bold heading (`/config`'s categories); a filter ranks sections within their group and groups by their best section, so a group never splits |
| `confirm` | `confirm.go` | the one yes/no question |
| `matchFields`, `searchWords` | `model_search.go` | the one fuzzy matcher every filter uses |

search keeps exact/prefix matches ahead of identifier initials, substrings, and word-local abbreviations; initials span identifiers or two-word labels, not arbitrary prose. the web matcher in `web/src/lib/format.ts` follows the same rules. tokens include unicode letters, numbers and combining marks, and punctuation explicitly typed in the query stays significant (`c++` is not `c`). matching uses simple lowercase per scalar, without accent stripping or canonical normalization; positions and gap scores count scalars, then highlights map back to the original text (byte offsets here, utf-16 offsets on the web). `test/fixtures/search/cases.json` pins order and highlights in scalar positions for both clients.

`pageStatus` (`page.go`) is the small state every screen embeds beside those: width and height, the load or save in flight, the last error and notice, and the generation that makes a stale reply harmless (`settle`). every command carries the generation it started under.

on the shared look: `/model`, `/sessions`, `/folders`, `/extensions`, `/skills`, `/instructions`, `/mcp`, `/webhooks`, `/discord`, `/config` (`/settings`), `/tree`, `/quota`, `/usage`, `/context`, `/login`, and the daemon-driven pages (`/work`, `/paperclips`, `/schedule`, `/links`, run jobs, web-search order).

not on it, on purpose: the chat (a transcript is not a list) and the agents canvas (a graph). the agents delete question still uses `confirm`. the canvas orders and folds agents by the rule it shares with the web client ([the order of agents](agents.md#the-order-of-agents)); typing there writes to the agent, so its search opens on `ctrl+f` instead of being always live ([the orchestrator view](agents.md#the-orchestrator-view)).

a screen keeps the data it draws rather than a copy of it. the session listing is one `[]daemon.Session` the root model owns (`AppModel.Sessions`); the sessions screen holds that slice by reference (`SessionViewer.raw`) and orders pointers into it (`order`), so no part of the client carries a second copy of the records. the rows the screen draws — the order, its picker items, the grouped ranges — are built by `SessionViewer.ensure` when the screen opens (`Init`) or is drawn (`View`, `Update`), so a listing refresh in a chat that never opens it costs one slice header. once the rows exist they are kept current across refreshes, and the highlight and the search survive them. `shot_sessions_test.go` renders every state, and its model opens the screen before a state pokes at it, the way the client does.

## live compaction status

While the daemon reports live compaction progress, chat keeps its compacting phase visible through helper model calls and shows the current stage, that stage’s count when known, and elapsed time. Older daemons without progress retain the `compacting context` status. Progress is not added to the transcript.

## window title

the client can name its terminal window after the active session (`window_title.go`). it is off by default, since session names can be private and a title shows in taskbars, tmux status lines and screen shares. `ALBEDO_WINDOW_TITLE` is read once at startup, ignoring case and surrounding spaces: `name` (or `on`, `1`, `true`, `yes`) sets `<session name> — albedo`, or `albedo` with no session or an unnamed one; `id` also appends ` [<full session id>]` so a window manager script can focus the window that already holds a session instead of opening another. anything else, or unset, leaves the title alone. Bubble Tea clears a title it set on exit. names are untrusted: escape sequences, control and format runes (bidi overrides included) are dropped and the name is capped at 120 runes; the id is never cut.

## layout

- the title is `brand("albedo") + " " + Muted("/command")`. the frame draws the rule and the right-hand summary.
- at width >= 96 and height >= 14 the detail pane sits beside the list. below that it stacks under the list when the body has at least 12 rows (the pane gets two fifths of the body), and is dropped otherwise; a screen that sets `summary` then keeps one line of it above the keys, at height 16 and up. a screen supplies `pane` and `summary` and gets all four behaviours; it never decides.
- the frame clips to the terminal once. screens do not truncate, pad or count rows, and there are no `Height-N` constants.
- the filter line is hidden only while a form is open over the list.
- `footerLine(width, hints, status, urgent)` builds the footer: keys on the left, a status on the right. an urgent status (error, notice, work in flight) takes rows of its own above the keys (wrapped, two at most) when it does not fit beside them; any other status (a count, an age) shows only when every hint fits beside it.
- list hints most important first and `esc` last. `fitHints` sheds the least important from the end and keeps `esc`; the keys lose their labels only when not even three labelled hints fit.
- an empty list says why in `listView.Empty`, wrapped; the pane stays blank rather than repeating it. errors and notices go in the footer status, never into rows. `notice(text, warns)` colours a notice: yellow is for questions and warnings, a save that went through is green.
- everything starts at column 1, the list's selection bar at 0. rows drawn in the list's place (a form, a guide) go through `inset`, and the frame pads a short body so the footer stays on the last row.
- a list scrolled into a group shows that group's heading on its top row, and never ends on a heading with none of its rows. stacked at narrow sizes, the pane takes the rows a short list leaves blank, and is still cut from the bottom, so a pane lists first what the screen's state is about (the url, the scope a confirm changes, a problem). a list with nothing shown has no pane.
- a pane shows what used to need enter to see (an mcp server's settings, a webhook's url and state, a skill's source). nothing important lives only below the list.

## keys

the filter is always live and focused, so a bare letter is typed into it. no list screen has a bare-letter action, and none toggles on space. `esc` is always back, even with text typed; inside a confirm it cancels the confirm, inside a form it cancels the form.

these mean the same thing on every screen that has them:

| key | does |
| --- | --- |
| up/down, ctrl+p/ctrl+n, pgup/pgdn | move (owned by `listView`) |
| enter | the row's main action |
| shift+enter, alt+enter | the same action for this session only, where a screen has a session scope |
| ctrl+x | drop this session's own choice and follow global |
| ctrl+d | delete, remove or unlink, always after a confirm |
| ctrl+e | edit |
| ctrl+o | add, create, link |
| ctrl+r | refresh, or retry a failed load |

other chords belong to one screen and say so in their hint: `ctrl+t` (enable an extension on `/skills`, reply or toggle on pages, agent access on `/webhooks`), `ctrl+g` (enable an mcp server, new webhook secret, done or acknowledge on pages), `ctrl+l` (copy a webhook url, sign in on `/folders`), `ctrl+w` (webhooks or discord from `/extensions`), `ctrl+a` (actions menu on pages, archive on `/sessions`), `ctrl+s` (save a form, pin a session).

known exceptions to the table: on `/sessions` and on `/login`'s profile rows `ctrl+r` renames (on `/folders` it retries), and on the agents canvas `ctrl+x` deletes and `ctrl+f` finds an agent. on `/discord` a bot's channels cycle their delivery on space (Discord channel names have no spaces, so the filter never needs one) and `ctrl+t` toggles mentions-only; `tab` switches between its channels and DMs. pages use `ctrl+x` for dismiss or stop. on `/model` `tab` raises or restores the highlighted model's cap and `ctrl+e` edits the window it compacts at (see [compact-at](models.md#compact-at)); both save when you press tab or confirm the field, not with the model switch; on `/config` `ctrl+x` drops a setting's saved value so its default applies, and `enter` and `ctrl+e` both edit the highlighted field, which is the one save the screen has. a terminal without the kitty keyboard protocol sends plain enter for shift+enter, so the confirm on `/extensions`, `/skills` and `/mcp` names its scope ("globally?" or "for this session only?") and a mixup is visible before enter.

## confirms

`confirm` is the only way a screen asks. enter does it, esc or ctrl+c cancels, every other key is ignored, so a stray press while you read the question changes nothing. never "any other key cancels" and never `y`. a confirm is for destructive or far-reaching actions (delete, a new secret, enabling something that reloads the session); toggles that are cheap to undo act directly. a failed attempt keeps the question open with enter as retry. when the screen already knows the answer is no (a `/login` account a profile still pins), it says why and what to do instead rather than asking.

the one question a letter answers is the chat's direnv question above an empty composer (`y`, `n`); it holds back every other letter instead, so typing past it never answers it ([direnv](direnv.md#in-the-tui)).

## adding a screen

1. embed `pageStatus`, `listView` and `confirm`; rebuild rows with `setRows`.
2. ask the confirm first with `confirm.ask(what, target, verb, prompt)`, act on `confirm.key`. re-read the list after every change, refused ones too, and keep the rows a failed read would otherwise clear: a reply with no listing is not an empty listing (`settle` does this).
3. draw with `listView.frame(title, right, footer).view(w, h)`. build the footer with `footerLine`, or `confirm.footer` while asking.
4. call `listView.update` for movement and typing and compute its command before returning the model (`cmd := m.listView.update(msg); return m, cmd`). go does not promise the order in which `return m, m.listView.update(msg)` reads `m` and runs the call, and the returned model can miss the filter change.
5. register the screen's states for the gallery (below).

## extensions

`/extensions` groups the catalog by its `shelf`: memory, reach, channels, providers, builtins. The picker owns folding; `listView` keeps selectable shelf headings with matching rows, including results inside folded shelves. Providers and builtins start folded. Opening builtins explains that disabling one also disables its dependants.

Every row keeps the everywhere and here columns. A dot means this session follows everywhere; a bold value is its own choice. Each open shelf repeats the column labels in its sticky heading. Memory strategies use radio dots; notes is a separate `+ notes` layer. Enter changes everywhere, shift+enter changes here and reloads, ctrl+x follows everywhere again. Picking a different memory strategy asks to switch and explains what remains readable. The title counts own choices, and the pane shows the description, both scopes, needs, provides and quarantine failures.

## seeing the screens

`ALBEDO_SHOT_DIR` makes tests write what a view draws. nothing is written without it, so the gate never creates files. `shotTerminal(t)` gives the styles a real terminal with its own palette would get; without it a test falls back to reverse video and the selection looks wrong.

```
ALBEDO_SHOT_DIR=/tmp/shots go -C cli test ./internal/tui -run TestShotGallery -count=1
python3 test/manual/tui_shot.py /tmp/shots
```

each screen calls `registerShots("<screen>", states...)` from its `shot_<screen>_test.go`. `TestShotGallery` draws every registered state at 120x30 (wide), 100x24, 80x24 and 70x20 (narrow); the middle two sit either side of `paneMinWidth`, where the pane moves from beside the list to under it. `tui_shot.py` turns each `.ans` into a png (needs `rsvg-convert` and ImageMagick) and builds contact sheets, `sheet-<screen>-<n>.png`, six states per sheet so each stays under the 2000px edge a model can read. run one screen with `-run TestShotGallery/<screen>`.

cover every state a person would want to look at: the list, a filter typed, no match, each confirm, loading, empty, load failed, a notice, a form open. look at the sheets after a layout change; text dumps hid a patchwork selection and a collapsed footer that the pictures showed at once.

## the /cd question

`/cd host:/path`, typed or picked in `/folders`, asks one question when the folder is on another host (`cd_question.go`, `cd_move.go`); a local `/cd` moves as it always did. The box is centred over the dimmed screen (`overlay`), 60 columns, or the width less two under 64. It names the folder, asks "Copy memory and move the agent to this machine's daemon?", and says faintly that no runs only the model's python kernel there while the agent loop stays here.

- **yes** moves the whole session to that host's daemon (`POST /sessions/{id}/move`, then `GET /transfers/{id}` every half second). It is highlighted once `GET /transfers/preflight` says the target can take it, unless a key already moved the highlight. while the preflight is out it reads "checking host"; when it says no, yes is "unavailable" with the reason under it and ↑↓ skips it.
- **no** is today's remote kernel (`moveCmd`), and works while the check is still out.
- keys: ↑↓ (or tab) move, enter does the highlighted line, esc changes nothing, every other key is ignored. while moving, esc hides the box and the chat's status line carries the progress; a failure brings the box back with the error, enter retries under a new transfer id.

When the move is active this TUI opens the session on the new daemon at once (`attach`): `cli/internal/attach` reads the target daemon's `daemon.json` (its albedo home from the transfer, else `~/.albedo`) over ssh into memory, adds `-O forward -L` to the host's ControlMaster (the same master and control path rules as `priv/python/albedo_ssh.py`), and attaches through the forwarded port. The token never reaches argv or disk. Every step has a deadline (ssh connects in 10 s, the whole attach in 60 s), so a target that does not answer ends in the chat's banner, never a hang. The attached view is a second `AppModel` (`nested`) that takes every message until it quits; quitting it returns to this daemon's session list, and the forward is cancelled then (`-O cancel`), or when the TUI exits.

When the move reaches `checklist` (the target is live, this copy still runs) the box turns into the checklist (`cd_checklist.go`): every binding finishing disarms here, from the move's `bindings`, each with its kind and label, a schedule's or heartbeat's prompt and cadence, a webhook's old address and the new one to re-point its sender to, the discord bot with its channels. Under them are two lines, "disarm all and finish the move" and "later" (one choice, all or later); ↑↓ moves, enter does the highlighted line, esc is later. Finish posts `POST /transfers/{id}/finish`; a finished move opens the session where it went, as above. A finish that leaves the move in checklist marks each binding ✓ disarmed, ✗ failed (with its error) or · pending, shows the move's error, and enter retries. Later closes the box with the move waiting (`Session.MovePending`): the list row reads "↗ host · pending" ("↗ pending" where the model column is narrower) with the ↗ glyph in the warning colour, so it does not pass for a finished move; its pane says "moving to host · checklist pending"; its chat has a banner whose enter, on an empty composer, reopens the checklist, read afresh with `GET /transfers/{id}`. `/cd` on that session reopens it too. A checklist taller than the screen lists the bindings that fit and says how many more there are.

A moved session keeps a read-only record here (`Session.Moved`). Its list row reads "moved to host" with ↗, its pane names the target workspace, and its chat shows a banner above the composer: where it went and `enter open it there`; a failed attach shows the error and the albedo home under it. Enter carries a draft along; a slash command still runs here. Gallery states: `cd/*`.

## User shell commands

A human composer input beginning with `!` is submitted to the daemon shell resource (`!echo "foobar"` runs the text after the prefix). This is an explicit user action, not a slash command or model tool: assistant replies, notes, mail, and replayed text are never dispatched. Other prompt and slash-command parsing is unchanged. A rejected or uncertain submission keeps the composer draft; its client UUIDv7 is reused for a retry, and the client queries that same resource after an ambiguous response.

The Go client sends slash-prefixed `/sessions/.../shell-commands/...` paths through the shared HTTP transport. `cli/test/e2e/tui_shell_test.go` drives the actual composer, output-expansion and cancel shortcuts against a real daemon, covering URL construction as well as execution.

The slash menu completes command names, and after a name and a space it completes that command's declared argument choices from the session's catalog (`CommandMenuModel.Matches`): `/reload ` offers `session`, `models` and `both`, `/kernel ` offers `upgrade` and `restart`, and a typed prefix narrows them. A command whose argument takes free text, like a skill's, shows nothing, so prose after its name stays prose. Gallery states: `chat/command-argument-choices`, `chat/command-argument-filtered`.

The daemon owns execution. A shell command uses the workspace's default/login shell with no TTY, interactive stdin, or persistent cwd/environment. Only one user shell command may run at a time; it may run while an agent is active. Remote workspaces are rejected rather than executed locally. The stream and reset snapshot restore command status, and committed `shell_command` history entries deduplicate with their live event by command ID/history sequence.

Shell cards appear even when verbose tool display is off. Execution status and model delivery are separate: a finished command waiting at the safe point says `queued for agent`, and after acknowledgement says `sent to agent`; running commands remain running, and legacy/unknown or detached delivery has no badge. The collapsed card shows at most five output rows; click its expand row or use `ctrl+shift+o` to fetch the retained output pages, and `ctrl+shift+x` or the visible cancel action stops the newest running command. Output is bounded at 16 MiB; the card says when the cap was reached. The preview and expanded capture are plain terminal text: ANSI/control sequences are stripped or neutralized before rendering, never replayed as terminal escapes or markdown.

## markdown

replies render through glamour, from our fork `tangled.org/okami.mom/glamour` (`replace` in `cli/go.mod`; v2.0.1 plus hooks). `glamour.WithExtensions` adds goldmark parsers and `glamour.WithElement(kind, fn)` renders a node kind, new or built in; `ansi.RenderContext.Width()` is the room left inside the current block. the fork also renders list items as blocks: every row after the marker's hangs under the item's text, so wrapped lines, paragraphs, code and display math stay inside the item (`style.List.LevelIndent` is 0 because the hang already indents nested lists). upstream glamour has neither hook, and prints a warning to stdout for a node kind it does not know, which corrupts the screen.

to add a construct, write its goldmark parser and node, then its element, in one file beside `markdown.go`, and pass both in `markdownRenderer`. `math.go` is the example: `$…$` and `\(…\)` inline, `$$…$$` and `\[…\]` on their own lines as display math, laid out in unicode by `termtex`. a lone `$` opens only before a non-space and after no word character, and closes only before no word character, so `$5` and `$HOME/$USER` stay text. display math that has not closed yet, or that termtex cannot read, shows as its source. `fenceAfter` treats open display math like a code fence, so streaming never splits it into blocks. use `ansi.BaseElement{Verbatim: true}` for laid-out text; without it glamour removes markdown escapes from the token.

markdown's colors are ink accents (`markdownAccents` in `ink.go`), palette hues made legible on the background: headings violet, strong text yellow toward red, inline code green, links blue, math cyan. headings and strong text sit at a higher contrast than the others. without reported colors each falls back to its palette slot.

a reply still arriving renders block by block (`growingMarkdown` in `markdown.go`, rows in `liveRender` in `chat_history.go`): a top-level block is rendered once against the block before it (`markdownPiece`), framed, wrapped and hung on the rail once, and kept; a draw renders, wraps and measures only the block still growing, so a 30 KB reply costs a draw what its newest block costs rather than the whole reply. the scan that finds block boundaries (`blockScan`) reads only the text that arrived since the last draw, and stops at the last newline while a line is still coming, since half a line cannot be told from a whole one.

a piece ends at a *position* in the rendering, not at the end of a row: the spaces that fill out a row arrive with the piece after it, so a row can be split across pieces. `liveRender` therefore frames only the lines a piece completed and carries the line still growing (`line`) into the next piece, which is why the rows a draw shows are the rows of the whole rendering and not of a piecewise one. a thought is greyed through the same `faintRows` the settled path uses, `LiveHead`/`LiveBody` mirror `RenderAfter` row for row. text that cannot be split (a link definition, a raw `<pre>`) is rendered whole on every draw, which is what the live rows look like before the first block boundary. `live_rows_test.go` streams a reply with fences, lists, a table and display math and requires the live rows to equal a whole render's at every delta.

verbose tool cards use the same cached chroma colors for python cells, shell calls and traced `run()` commands. displayed file contents use the language of their filename; ordinary displays stay markdown and printed output stays plain. wrapping keeps the copy marks, so copied code carries no colors.

code block themes are built once per palette (`codeStyle`, kept in a `sync.Map` keyed by the ink) and handed to chroma's formatter directly; `codeTheme` only names it in chroma's registry, because glamour resolves a code block's theme by name.

chroma is our patched copy: `cli/third_party/chroma` (`replace` in `cli/go.mod`; v2.27.0 plus `cli/third_party/chroma.patch`). `charm.land/glamour/v2/ansi` reaches chroma through its `lexers`, `styles` and `quick` packages, so upstream parsed the config of all 279 embedded lexers and all 74 embedded styles at init, in every client, and kept them for as long as it ran: 511 kB of live heap on a resting client (365 kB of lexers, 146 kB of styles). the copy reduces an embedded lexer to what it can be found by — name, aliases, file patterns, mime types, whether it analyses text — and builds its config, rules and compiled analysers the first time a lookup, a file name or a snippet reaches it; a style is parsed on the first `Get` of its name, and `Registry` fills as styles are built, so `Register` and glamour's by-name lookup still find ours. a `LexerRegistry` carries a `Lookup` function so a rule that names another lexer (`Using`) reaches one that is not built yet. a lexer's rules were already lazy upstream; what this removes is every config nobody asked for. `chroma_patch_test.go` renders the languages a reply names and the file names a diff names, in both palettes, against `testdata/chroma_highlights.golden` taken from the stock module, `chroma_lookup_test.go` pins lookups by name, alias, file name, ignored suffix, mime type and content, and both fail if the `replace` is dropped.

the transcript keeps a window, not the whole session: `settledLines` holds at most `MaxSettledLines` rows or `MaxSettledLinesBytes` (`chat.go`), stretched by `readingSlack` while you are scrolled up, and `BoundedHistory` keeps at most 500 entries or 2 MB of source behind it, re-reading older entries from the daemon as you scroll. every replayed or prepended entry is rendered once even when its rows are dropped straight away: a span's height is only known by rendering it, and `captureAnchor` places the reading position by those spans. so a rebuild renders every retained entry, and the markdown piece cache is what makes that cheap — on the 500-entry bench fixture a warm rebuild is ~40 ms and 6 MB of allocation, a cold one (cache emptied) ~350 ms and 66 MB (`BenchmarkRebuild`). a piece is keyed by its block, its width, and a digest of the block before it, never by that block's text: the text is already cached once as the block it is, and a copy in every key that follows it spent 184 kB of the 1.15 MB a cold rebuild of the captured fixture fills on the same bytes twice. that is the exchange rate for any scheme that keeps fewer rendered blocks or rows to save heap: about a megabyte of cached markdown buys back a quarter-second of scrolling.

## the frame

the chat header keeps the model and optional reasoning effort at the right of its title rule. when the persisted session fast flag is true it adds a small `⚡` after `model:effort`; off is unchanged. the flag comes from the session snapshot and the daemon's normal pushed session updates, not a client-side probe.

the chat's frame is one string: header, notices, the transcript pane, the status line, the chips, the composer, the command menu and the footer, joined and padded. three pieces cost more than building all the rest, so each is built once per change and reused (`frameCache` in `chat_view.go`):

- the transcript body: the viewport's rows padded to the pane's width with the glance column appended beside them (`joinBody`), cached on the pane's rows, its width and the column.
- the glance column: the sidebar's rows rendered and padded to its width, cached on the glances the daemon sent (compared by the fields a row draws from: the title, and each row's id, text and tone), the aged background jobs, and the width and height. a status poll replaces the glances wholesale, so an equal list reuses the column.
- the input block: `textarea.View()` splits and re-wraps the draft and pads its whole viewport on every call. cached on the value, the caret, the size, the placeholder and the focus — and any message that reaches the textarea forgets it, because a selection or the virtual cursor moves without changing those.

everything else (header, status line, chips, separators, footer) is rebuilt every frame: that is a few microseconds, and building it means it cannot be stale. the padded rows are kept too, so a frame nothing changed in returns the very string it returned last time, and Bubble Tea skips parsing and painting it (`viewEquals` in its renderer). every input to a cache is compared by value rather than hashed: a stale screen is worse than the comparison.

`frame_cache_test.go` replays a scripted session through the cached and from-scratch paths and requires the same bytes at every step.

## terminal output

bubble tea is our patched copy in `cli/third_party/bubbletea` (`replace` in `cli/go.mod`; v2.0.10 plus `cli/third_party/bubbletea.patch`). upstream flushes from a ticker at the program's fps for as long as it runs, so an idle client still woke 60 times a second to compare an unchanged frame: about 80% of a resting client's cpu. the copy's frame writer sleeps until `render()` or `execute()` asks for a frame, then paints at most once per frame interval, so the fps cap still coalesces a stream and a change paints right away instead of on the next tick. anything that writes to the terminal outside `View` must go through `execute` so it gets flushed. the copy also hands a `tea.Exec` command's result (the prompt editor, ssh sign-in) to the model before any key read once the terminal is back; upstream sent it from a goroutine, so ctrl+g pressed as the editor closed reopened it on the old draft (`bubbletea_exec_test.go`). to bump bubble tea, copy the new release over the directory and reapply the patch; `TestBubbleteaIsThePatchedCopy` fails if the `replace` is dropped.

ultraviolet is our patched copy as well, in `cli/third_party/ultraviolet` (`replace` in `cli/go.mod`; the fork version go.mod pinned before, plus `cli/third_party/ultraviolet.patch`). a cell held its style as three color interfaces and its link as two strings — 112 bytes — and a screen is one cell per column and row, so a 200x50 screen cost 1.1MB although a handful of styles cover it, and bubbletea's frame buffer (sized to the frame's content, which is taller than the screen whenever the view is) 3.1MB on its own. the copy shares one style record and one link record between the cells that have them, so a cell is 40 bytes. `Cell.Style` and `Cell.Link` are pointers, nil for the zero style and link, and cells compare with `Cell.Equal` rather than `==`. rendering is unchanged byte for byte: `TestUltravioletRendersLikeStock` replays a scripted set of frames (colors, attributes, hyperlinks, wide graphemes, resizes, a frame taller than the screen) through a renderer and compares what a terminal would receive against `cli/internal/terminal/testdata/ultraviolet_frames.golden`, taken from the unpatched module; `TestUltravioletIsThePatchedCopy` fails if the `replace` is dropped.

transcript rows carry private `albedo:` APC marks for copy, wrap joining and click targets. they stay in the chat's internal rows (`frameLines`), but no frame carries them: `ChatModel.View` strips them (`stripPrivateMarks`) as it joins the string Bubble Tea sees, and `AppModel.View` scans the other screens, which carry none. ultraviolet preserves APC payloads; terminal.app prints unknown ones, which corrupts the layout. remove only our private marks, not styling, hyperlinks or graphics sequences. the real-daemon TUI driver's view assertion checks the raw content before `ansi.Strip` can hide a leak.

the view asks the terminal to report focus (`tea.View.ReportFocus`), so a client can stop animating while its terminal is in the background. a terminal or multiplexer that never reports focus never sends those messages and behaves as it always did; tmux forwards them only with `focus-events on`.

ctrl- or cmd-click on a transcript row opens the file it names (`editor.go`, `openFileAt`); a plain click keeps its row action. the token under the click wins, else the row's only existing file; a numbered diff row opens its file at that line, read after the rail (`rowBody`). only regular files that exist under the workspace (or absolute) open. inside zed's or a vs code family terminal (`TERM_PROGRAM`, `VSCODE_PID`, `ZED_TERM`) the file opens through that editor's cli in the background; otherwise through `$EDITOR`, run on the terminal with `tea.Exec` unless it is a gui editor. `cli/test/e2e/tui_open_file_test.go` clicks real rendered rows.

## side questions

`chat_btw.go` renders `/btw` in an overlay while the transcript updates behind it.
Esc dismisses the panel without interrupting the main turn. Arrow and page keys
scroll the answer; Enter continues in a new session. Gallery states: `btw/*`.
See [side questions](sessions.md#side-questions) for admission and lifetime rules.

## history navigation

`/tree` rewinds the current session in place to before a selected user message (`GET /sessions/{id}/history?view=checkpoints` lists them, `POST /sessions/{id}/rewind` cuts). In the picker `enter` rewinds, `ctrl+s` rewinds and asks for a summary of what it removes, and `ctrl+g` forks a new session instead (plain letters stay with the type-to-filter field); each asks first, with the usual enter-or-esc question. `/fork` opens the same picker with only the fork, as `/tree` used to. A rewind keeps the session's id: the app rebuilds its chat model for that id so the daemon's reset hydrates it fresh, puts the removed message back in the composer unless a draft is there (a draft wins), and adds a note naming the archive the earlier conversation went to. See [rewind](sessions.md#rewind).

## chat liveliness

the chat wakes up for a handful of reasons, and each one is priced:

| wakeup | when | cost |
| --- | --- | --- |
| face tick (`faceInterval`, 500ms) | only while the person waits on the session: a message on its way, a turn running, a tool working, a host being reached (`ChatModel.animating`) | one `View()` and one frame flush |
| status read | one safety read a minute while the stream is healthy (`statusPollCmd`) | one `GET /sessions/{id}?view=status` and a frame; the daemon answers from the session's memory and its kernel, observing the composition only when no stream has published the sidebars ([sessions](sessions.md#live-status-without-a-poll)) |
| live reply draw | at most once per `liveFrame` (120ms) while a reply grows, or 4x the last render | rendering the block still growing, and framing what it adds |
| agents canvas frame | 120ms while a node moves (`agentsFrame`) | one canvas frame |

the stream is one long-lived zstd-coded response ([sessions](sessions.md#stream-failures-and-recovery)), so the client's decoder lives as long as it does: it holds twice the window a frame declares, and the daemon codes streams with a 64 KiB window for exactly that reason (a 512 KiB window cost a resting client about 1.2 MiB of heap; 64 KiB costs about 200 KiB). `content_coding_test.go` fails if a coded body asks for a bigger window.

a reset replaces the chat's history and clears its notices, except a subscription's first (`reason: initial`): that one can land after the chat already reported something local, such as an editor that exited with an error.

what the client shows about the kernel and the sidebar is pushed, not polled: the stream's reset carries everything on attach, `kernel` arrives when the job facts change, and `glances` when the sidebar's values do. the minute-long read is there for a daemon too old to push them (the events are additive, so an old daemon simply never sends them); a live event bumps `statusRevision`, which drops any reply already in flight.

python cells show their title (supplied by the daemon on history entries and progress events, falling back to line 1 for older daemons) in collapsed tool rows (`python · <title>`), burst summaries (`python <title>`, capped at 48 display columns), and live action rows (`running <title>`).

background work is not a wait. an idle session whose `run()` jobs are still going keeps the status line's static marker (`N background jobs running · <command>`) and the sidebar's job glance, both kept current by the pushed facts, and draws no face: an hour-long job costs the client nothing per second. the face only moves for what the person is waiting on, which is also why an idle session with a job shows the composer's hint — it is a session you can type into.

Fast-mode sessions use a second, shared four-frame running-face pool for preparing, thinking, responding and working. Speed trails grow into reserved prefix cells while the runner stays put; the 500ms cadence and seeded per-mood stretch selection are unchanged. Connecting, compacting and stopping, plus every finished face, remain unchanged.

a terminal that reports focus (`ReportFocus`, bubbletea's `FocusMsg`/`BlurMsg`) also says when nobody is looking: losing focus ends the face animation, and focus coming back reads status at once and starts the face again. a terminal that never reports focus never blurs, and behaves as it always did.

## tests

unit tests here catch what the daemon e2e cannot drive: key routing, stale replies, in-flight save rendering, footer fitting. the screen-level scenarios in `cli/test/e2e` drive the real daemon through the same keys. when a screen changes keys, update both and the gallery state that shows the footer.

## artifacts

Each artifact a burst made or revised gets a row under it, open or closed, at the newest version the burst wrote: `↗ open artifact albedo made for you: <title> · ⧉`, or `↗ open artifact albedo updated: <title> · v<n> · ⧉` after the first version (`artifactRow`, `newestArtifacts`; the summary says `made <title>` or `updated <title>`, as the web client does). A click opens that version in the browser without blocking the screen, or copies its URL when clicking `⧉`: the TUI reads the artifact's key from `GET /extensions/artifacts/items/{id}`, finds `albedo web` through `$ALBEDO_HOME/web.json` (`webui.ManifestAlive`: its pid lives and its url answers) or starts `albedo web --no-open` detached, logging to `$ALBEDO_HOME/web.log`, and waits up to 8 s for it, then opens or copies `<url>/frame/{id}.{key}/{version}/`. A deleted artifact says so.

## skills

A loaded skill gets a faint `skill · <name>` row: under the user's message for a slash activation (`HistoryEntry.Skill`, from the entry's `skill` JSON part), and under the burst whose cell loaded it, open or closed, once per name (`skillRow`). The burst's summary leaves skills to those rows; a cell that did nothing but load one reads as the python cell it was. The sidebar's `skills` glance lists every skill the session loaded; a glance row whose id is its own text shows no `#id`. See [skills](skills.md#loaded-skills). Gallery states: `chat/transcript-skills`, `chat/transcript-skill-only`.
