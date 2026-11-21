//// Durable editable session state. Callers validate runtime policy before
//// committing a candidate on the shared store connection.

import albedo_bytes/scalars
import gleam/bit_array

import albedo/refusal.{type Refusal}
import albedo/session/family
import albedo/storage/operations
import albedo/usage/usage
import albedo_model as types
import albedo_sdk/store
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Preferences {
  Preferences(pinned: Bool, pin_order: Option(Int), archived: Bool, opens: Int)
}

pub type Selection {
  Selection(
    extensions: Dict(String, Bool),
    skills: Dict(String, Bool),
    instructions: Dict(String, Bool),
    mcp: Dict(String, Bool),
  )
}

pub type Configuration {
  Configuration(
    id: String,
    name: Option(String),
    automatic_name: String,
    workspace: String,
    provider_profile: String,
    model: String,
    effort: Option(String),
    fast: Bool,
    cyber_access: Option(String),
    /// The window compaction measures against, instead of the model's.
    context_window: Option(Int),
    revision: Int,
    family: family.Facts,
    preferences: Preferences,
    selection: Selection,
  )
}

pub type Version {
  Version(revision: Int, family_revision: Int)
}

pub type SelectionPatch {
  SelectionPatch(
    extensions: Option(Option(Dict(String, Option(Bool)))),
    skills: Option(Option(Dict(String, Option(Bool)))),
    instructions: Option(Option(Dict(String, Option(Bool)))),
    mcp: Option(Option(Dict(String, Option(Bool)))),
  )
}

pub type Patch {
  Patch(
    name: Option(Option(String)),
    provider_profile: Option(String),
    model: Option(String),
    effort: Option(Option(String)),
    fast: Option(Bool),
    cyber_access: Option(Option(String)),
    context_window: Option(Option(Int)),
    pinned: Option(Bool),
    archived: Option(Bool),
    /// Where the session sits among the pinned: before the named pinned
    /// session, or last for None.
    pin_before: Option(Option(String)),
    selection: SelectionPatch,
    catalog_revision: Option(String),
  )
}

pub type Visit {
  Visit(visit_id: String, session_id: String, opens: Int)
}

/// Catalog identity and the key runtime loaders use are captured together.
pub type Choice {
  Choice(kind: String, candidate: String, preference_key: String, enabled: Bool)
}

pub type Edit {
  Edit(
    expected: Version,
    candidate: Configuration,
    protocol: types.Protocol,
    choices: List(Choice),
    pin_before: Option(Option(String)),
    append: fn(sqlight.Connection) -> Result(Nil, String),
  )
}

pub fn display_name(value: Configuration) -> String {
  case value.name, value.family.member {
    Some(name), _ -> name
    None, Some(member) -> member.name
    None, None -> value.automatic_name
  }
  |> clean_name
  |> option.unwrap("")
}

/// Human session names are one display-safe line. Their creation intent remains
/// exact; names replace controls and invisibles, fold whitespace, and contain
/// at most 4096 Unicode scalars even when one grapheme contains many marks.
pub fn clean_name(name: String) -> Option(String) {
  let assert Ok(masked) =
    bit_array.to_string(mask_name_controls(<<name:utf8>>, <<>>))
  let clean =
    masked
    |> string.trim
    |> string.split(" ")
    |> list.filter(fn(part) { part != "" })
    |> string.join(" ")
    |> scalars.take(4096)
    |> string.trim
  case clean {
    "" -> None
    _ -> Some(clean)
  }
}

pub fn apply(current: Configuration, patch: Patch) -> Configuration {
  let name = option.unwrap(patch.name, current.name)
  let name = option.then(name, clean_name)
  let preferences =
    Preferences(
      ..current.preferences,
      pinned: option.unwrap(patch.pinned, current.preferences.pinned),
      archived: option.unwrap(patch.archived, current.preferences.archived),
    )
  Configuration(
    ..current,
    name: name,
    provider_profile: option.unwrap(
      patch.provider_profile,
      current.provider_profile,
    ),
    model: option.unwrap(patch.model, current.model),
    effort: option.unwrap(patch.effort, current.effort),
    fast: option.unwrap(patch.fast, current.fast),
    cyber_access: option.unwrap(patch.cyber_access, current.cyber_access),
    context_window: option.unwrap(patch.context_window, current.context_window),
    preferences: preferences,
    selection: Selection(
      apply_choices(current.selection.extensions, patch.selection.extensions),
      apply_choices(current.selection.skills, patch.selection.skills),
      apply_choices(
        current.selection.instructions,
        patch.selection.instructions,
      ),
      apply_choices(current.selection.mcp, patch.selection.mcp),
    ),
  )
}

fn apply_choices(
  current: Dict(String, Bool),
  patch: Option(Option(Dict(String, Option(Bool)))),
) -> Dict(String, Bool) {
  case patch {
    None -> current
    Some(None) -> dict.new()
    Some(Some(changes)) ->
      dict.fold(changes, current, fn(choices, key, choice) {
        case choice {
          Some(enabled) -> dict.insert(choices, key, enabled)
          None -> dict.delete(choices, key)
        }
      })
  }
}

pub fn choices_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Choice), String) {
  store.rows(
    db,
    "SELECT kind,candidate,preference_key,enabled FROM session_selection WHERE session=? UNION ALL SELECT 'extensions',name,name,enabled FROM session_extensions WHERE session=?",
    [sqlight.text(session), sqlight.text(session)],
    {
      use kind <- decode.field(0, decode.string)
      use candidate <- decode.field(1, decode.string)
      use key <- decode.field(2, decode.string)
      use enabled <- decode.field(3, sqlight.decode_bool())
      decode.success(Choice(kind, candidate, key, enabled))
    },
  )
}

/// Runtime validation precedes this call. Recheck the captured validators
/// inside the transaction so a concurrent family change cannot authorize it.
/// Returns the saved session and the other sessions whose pin number changed.
pub fn commit_in(
  db: sqlight.Connection,
  edit: Edit,
) -> Result(#(Configuration, List(String)), Refusal) {
  store.transaction_with(db, refusal.Unavailable, fn() {
    let candidate = edit.candidate
    use _ <- result.try(family.open_in(db, candidate.id))
    use current <- result.try({ read_in(db, candidate.id) |> refusal.storage })
    case
      current.revision == edit.expected.revision
      && current.family.revision == edit.expected.family_revision
    {
      False -> Error(refusal.ConfigurationChanged)
      True -> {
        use _ <- result.try({
          store.run(
            db,
            "UPDATE transcript SET provider=? WHERE session=? AND provider IS NULL AND ?<>''",
            [
              sqlight.text(current.provider_profile),
              sqlight.text(candidate.id),
              sqlight.text(current.provider_profile),
            ],
          )
          |> refusal.storage
        })
        let pinned = candidate.preferences.pinned
        use pin_order <- result.try(case pinned, current.preferences.pinned {
          False, _ -> Ok(None)
          True, True -> Ok(current.preferences.pin_order)
          True, False ->
            {
              store.one(
                db,
                "SELECT COALESCE(MAX(pin_order),-1)+1 FROM sessions",
                [],
                decode.field(0, decode.int, decode.success),
                "pin order unavailable",
              )
              |> refusal.storage
            }
            |> result.map(Some)
        })
        use _ <- result.try({
          store.run(
            db,
            "UPDATE sessions SET name=?,provider=?,model=?,protocol=?,effort=?,fast=?,cyber_access=?,context_window=?,pinned=?,pin_order=?,archived=?,config_revision=config_revision+1 WHERE id=?",
            [
              nullable_text(candidate.name),
              sqlight.text(candidate.provider_profile),
              sqlight.text(candidate.model),
              sqlight.text(types.protocol_name(edit.protocol)),
              nullable_text(candidate.effort),
              sqlight.int(case candidate.fast {
                True -> 1
                False -> 0
              }),
              nullable_text(candidate.cyber_access),
              sqlight.nullable(sqlight.int, candidate.context_window),
              sqlight.int(case pinned {
                True -> 1
                False -> 0
              }),
              case pin_order {
                Some(order) -> sqlight.int(order)
                None -> sqlight.null()
              },
              sqlight.int(case candidate.preferences.archived {
                True -> 1
                False -> 0
              }),
              sqlight.text(candidate.id),
            ],
          )
          |> refusal.storage
        })
        use _ <- result.try({ edit.append(db) |> refusal.storage })
        use renumbered <- result.try(move_pin(
          db,
          candidate.id,
          pinned,
          edit.pin_before,
        ))
        use _ <- result.try({
          store.run(db, "DELETE FROM session_selection WHERE session=?", [
            sqlight.text(candidate.id),
          ])
          |> refusal.storage
        })
        use _ <- result.try({
          store.run(db, "DELETE FROM session_extensions WHERE session=?", [
            sqlight.text(candidate.id),
          ])
          |> refusal.storage
        })
        use _ <- result.try(
          list.try_each(edit.choices, fn(choice) {
            let enabled =
              sqlight.int(case choice.enabled {
                True -> 1
                False -> 0
              })
            case choice.kind {
              "extensions" -> {
                store.run(
                  db,
                  "INSERT INTO session_extensions(session,name,enabled) VALUES(?,?,?)",
                  [
                    sqlight.text(candidate.id),
                    sqlight.text(choice.candidate),
                    enabled,
                  ],
                )
                |> refusal.storage
              }
              _ -> {
                store.run(
                  db,
                  "INSERT INTO session_selection(session,kind,candidate,preference_key,enabled) VALUES(?,?,?,?,?)",
                  [
                    sqlight.text(candidate.id),
                    sqlight.text(choice.kind),
                    sqlight.text(choice.candidate),
                    sqlight.text(choice.preference_key),
                    enabled,
                  ],
                )
                |> refusal.storage
              }
            }
          }),
        )
        { read_in(db, candidate.id) |> refusal.storage }
        |> result.map(fn(saved) { #(saved, renumbered) })
      }
    }
  })
}

/// Puts a pinned session before another pinned one, or last. Only the pins
/// whose number must change are written: the moved one alone when a free
/// number lies between its new neighbours, else the fewest neighbours shifted
/// toward a free number. Returns the other sessions it renumbered, for the
/// caller to announce. Their configuration revision stays: a pin number is
/// never written from what a client read, so it cannot conflict with an edit.
fn move_pin(
  db: sqlight.Connection,
  id: String,
  pinned: Bool,
  before: Option(Option(String)),
) -> Result(List(String), Refusal) {
  case before, pinned {
    None, _ -> Ok([])
    Some(_), False -> Error(refusal.PinMoveUnpinned)
    Some(target), True -> {
      use pins <- result.try({
        store.rows(
          db,
          "SELECT id,COALESCE(pin_order,-1) FROM sessions WHERE pinned=1 ORDER BY pin_order,id",
          [],
          {
            use pin <- decode.field(0, decode.string)
            use order <- decode.field(1, decode.int)
            decode.success(#(pin, order))
          },
        )
        |> refusal.storage
      })
      let #(moved, others) = list.partition(pins, fn(pin) { pin.0 == id })
      let current = case moved {
        [#(_, order), ..] -> order
        [] -> -1
      }
      use #(earlier, later) <- result.try(case target {
        None -> Ok(#(others, []))
        Some(target) ->
          case list.split_while(others, fn(pin) { pin.0 != target }) {
            #(_, []) -> Error(refusal.PinTargetInvalid)
            split -> Ok(split)
          }
      })
      let changed = place(id, current, list.reverse(earlier), later)
      use _ <- result.try(
        list.try_each(changed, fn(entry) {
          {
            store.run(db, "UPDATE sessions SET pin_order=? WHERE id=?", [
              sqlight.int(entry.1),
              sqlight.text(entry.0),
            ])
            |> refusal.storage
          }
        }),
      )
      Ok(
        list.filter_map(changed, fn(entry) {
          case entry.0 == id {
            True -> Error(Nil)
            False -> Ok(entry.0)
          }
        }),
      )
    }
  }
}

/// The new numbers when `id`, numbered `current`, goes after `before` (nearest
/// first) and ahead of `after`. Pin numbers are never negative.
pub fn place(
  id: String,
  current: Int,
  before: List(#(String, Int)),
  after: List(#(String, Int)),
) -> List(#(String, Int)) {
  let low = case before {
    [#(_, order), ..] -> order + 1
    [] -> 0
  }
  case after {
    [] if current >= low -> []
    [] -> [#(id, low)]
    [#(_, next), ..] if current >= low && current < next -> []
    [#(_, next), ..] if low < next -> [#(id, { low + next - 1 } / 2)]
    [#(_, next), ..] -> {
      let up = shift_up(after, low, [#(id, low)])
      let down = case next > 0 {
        True -> shift_down(before, next - 1, [#(id, next - 1)])
        False -> Error(Nil)
      }
      case down {
        Ok(down) ->
          case list.length(down) < list.length(up) {
            True -> down
            False -> up
          }
        Error(Nil) -> up
      }
    }
  }
}

/// Numbers the pins above `previous` until one already is.
fn shift_up(
  pins: List(#(String, Int)),
  previous: Int,
  shifted: List(#(String, Int)),
) -> List(#(String, Int)) {
  case pins {
    [#(pin, order), ..rest] if order <= previous ->
      shift_up(rest, previous + 1, [#(pin, previous + 1), ..shifted])
    _ -> shifted
  }
}

/// Numbers the pins, nearest first, below `next` until one already is; an
/// error when that would go below 0.
fn shift_down(
  pins: List(#(String, Int)),
  next: Int,
  shifted: List(#(String, Int)),
) -> Result(List(#(String, Int)), Nil) {
  case pins {
    [#(_, order), ..] if order >= next && next == 0 -> Error(Nil)
    [#(pin, order), ..rest] if order >= next ->
      shift_down(rest, next - 1, [#(pin, next - 1), ..shifted])
    _ -> Ok(shifted)
  }
}

fn nullable_text(value: Option(String)) -> sqlight.Value {
  case value {
    Some(text) -> sqlight.text(text)
    None -> sqlight.null()
  }
}

pub fn initialise_in(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(
    store.add_columns(db, "sessions", [
      #("pinned", "INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1))"),
      #("pin_order", "INTEGER"),
      #("archived", "INTEGER NOT NULL DEFAULT 0 CHECK(archived IN (0,1))"),
      #("opens", "INTEGER NOT NULL DEFAULT 0 CHECK(opens >= 0)"),
      #(
        "cyber_access",
        "TEXT CHECK(cyber_access IS NULL OR cyber_access = 'daybreak_blue')",
      ),
    ]),
  )
  store.exec(
    db,
    "CREATE TABLE IF NOT EXISTS session_visits(id TEXT PRIMARY KEY,session_id TEXT NOT NULL,opens INTEGER NOT NULL,created_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS session_visits_expiry ON session_visits(created_at); CREATE TABLE IF NOT EXISTS session_selection(session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,kind TEXT NOT NULL,candidate TEXT NOT NULL,preference_key TEXT NOT NULL,enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),PRIMARY KEY(session,kind,candidate)); CREATE UNIQUE INDEX IF NOT EXISTS session_selection_preference ON session_selection(session,kind,preference_key);",
  )
}

pub fn selection_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Selection, String) {
  use rows <- result.try(
    store.rows(
      db,
      "SELECT kind,candidate,enabled FROM session_selection WHERE session=? UNION ALL SELECT 'extensions',name,enabled FROM session_extensions WHERE session=?",
      [sqlight.text(id), sqlight.text(id)],
      {
        use kind <- decode.field(0, decode.string)
        use name <- decode.field(1, decode.string)
        use enabled <- decode.field(2, sqlight.decode_bool())
        decode.success(#(kind, name, enabled))
      },
    ),
  )
  let choices = fn(kind) {
    rows
    |> list.filter(fn(row) { row.0 == kind })
    |> list.map(fn(row) { #(row.1, row.2) })
    |> dict.from_list
  }
  Ok(Selection(
    choices("extensions"),
    choices("skills"),
    choices("instructions"),
    choices("mcp"),
  ))
}

pub fn read_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Configuration, String) {
  use family <- result.try(family.capture_in(db, id))
  use selection <- result.try(selection_in(db, id))
  store.one(
    db,
    "SELECT name,title,COALESCE(desired_workspace,cwd),COALESCE(provider,''),model,effort,config_revision,pinned,pin_order,archived,opens,context_window,fast,cyber_access FROM sessions WHERE id=?",
    [sqlight.text(id)],
    {
      use name <- decode.field(0, decode.optional(decode.string))
      use automatic_name <- decode.field(1, decode.string)
      use workspace <- decode.field(2, decode.string)
      use provider <- decode.field(3, decode.string)
      use model <- decode.field(4, decode.string)
      use effort <- decode.field(5, decode.optional(decode.string))
      use revision <- decode.field(6, decode.int)
      use pinned <- decode.field(7, sqlight.decode_bool())
      use pin_order <- decode.field(8, decode.optional(decode.int))
      use archived <- decode.field(9, sqlight.decode_bool())
      use opens <- decode.field(10, decode.int)
      use context_window <- decode.field(11, decode.optional(decode.int))
      use fast <- decode.field(12, sqlight.decode_bool())
      use cyber_access <- decode.field(13, decode.optional(decode.string))
      decode.success(Configuration(
        id,
        option.then(name, clean_name),
        clean_name(automatic_name) |> option.unwrap(""),
        workspace,
        provider,
        model,
        effort,
        fast,
        cyber_access,
        context_window,
        revision,
        family,
        Preferences(pinned, pin_order, archived, opens),
        selection,
      ))
    },
    "session not found",
  )
}

/// Records the window a new session compacts against.
pub fn save_context_window_in(
  db: sqlight.Connection,
  id: String,
  window: Option(Int),
) -> Result(Nil, String) {
  case window {
    None -> Ok(Nil)
    Some(tokens) ->
      store.run(db, "UPDATE sessions SET context_window=? WHERE id=?", [
        sqlight.int(tokens),
        sqlight.text(id),
      ])
  }
}

/// The window this session compacts against, when one was set for it.
pub fn context_window(
  ledger: store.Store,
  id: String,
) -> Result(Option(Int), String) {
  store.read(
    ledger,
    "SELECT context_window FROM sessions WHERE id=?",
    [sqlight.text(id)],
    decode.field(0, decode.optional(decode.int), decode.success),
  )
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

/// A known visit returns its original count, even after subsequent visits or
/// session deletion. New identities increment and record together. A new
/// identity for a session that does not exist is `SessionNotFound`.
pub fn visit(
  ledger: store.Store,
  session_id: String,
  visit_id: String,
) -> Result(#(Visit, Bool), Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use known <- result.try({
        store.rows(
          db,
          "SELECT session_id,opens FROM session_visits WHERE id=?",
          [sqlight.text(visit_id)],
          {
            use session <- decode.field(0, decode.string)
            use opens <- decode.field(1, decode.int)
            decode.success(Visit(visit_id, session, opens))
          },
        )
        |> refusal.storage
      })
      case known {
        [visit, ..] ->
          case visit.session_id == session_id {
            True -> Ok(#(visit, False))
            False -> Error(refusal.IdConflict)
          }
        [] -> {
          let now = usage.now()
          use _ <- result.try(operations.validate_id(visit_id, now))
          use counts <- result.try({
            store.rows(
              db,
              "UPDATE sessions SET opens=opens+1 WHERE id=? RETURNING opens",
              [sqlight.text(session_id)],
              decode.field(0, decode.int, decode.success),
            )
            |> refusal.storage
          })
          // A missing session is final, not a store that may answer later.
          use count <- result.try(case counts {
            [count, ..] -> Ok(count)
            [] -> Error(refusal.SessionNotFound)
          })
          use _ <- result.try({
            store.run(
              db,
              "INSERT INTO session_visits(id,session_id,opens,created_at) VALUES(?,?,?,?)",
              [
                sqlight.text(visit_id),
                sqlight.text(session_id),
                sqlight.int(count),
                sqlight.int(now),
              ],
            )
            |> refusal.storage
          })
          use _ <- result.try({
            store.run(
              db,
              "DELETE FROM session_visits WHERE id IN (SELECT id FROM session_visits WHERE created_at<? ORDER BY created_at LIMIT 128)",
              [sqlight.int(now - operations.retention_ms)],
            )
            |> refusal.storage
          })
          Ok(#(Visit(visit_id, session_id, count), True))
        }
      }
    })
  })
}

fn mask_name_controls(bytes: BitArray, masked: BitArray) -> BitArray {
  case bytes {
    <<codepoint:utf8_codepoint, rest:bytes>> -> {
      let value = string.utf_codepoint_to_int(codepoint)
      case
        value <= 31
        || { value >= 127 && value <= 159 }
        || value == 173
        || value == 8203
        || { value >= 8206 && value <= 8207 }
        || { value >= 8232 && value <= 8238 }
        || { value >= 8288 && value <= 8297 }
        || value == 65_279
      {
        True -> mask_name_controls(rest, <<masked:bits, 32>>)
        False ->
          mask_name_controls(rest, <<masked:bits, codepoint:utf8_codepoint>>)
      }
    }
    _ -> masked
  }
}
