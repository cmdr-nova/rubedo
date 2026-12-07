//// Spill files and recovery drafts under `<home>/active-output`: one
//// append-only `.data` file and `.meta` lease per spilled segment, a
//// `draft-<session>.json` for inline text, and `usage.etf` under a 1 GiB cap.
////
//// `.meta` files and `usage.etf` are Erlang external terms. `owner` is stored
//// as an encoded term so dead distributed node atoms never trip `safe`
//// decoding. Spill writers share one home lock; drafts lock per session.

import albedo/workspace/disk
import albedo_bytes/digest
import albedo_clock
import albedo_protect
import albedo_sdk/http_api
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

const disk = 1_073_741_824

const lease_ms = 900_000

const read_limit = 262_144

const meta_limit = 4096

const unavailable = "active output storage is unavailable"

/// Which stream a segment holds.
pub type OutputKind {
  /// The answer people read.
  Text
  /// The model's reasoning.
  Thinking
}

/// A kind's stored and wire spelling.
pub fn kind_name(kind: OutputKind) -> String {
  case kind {
    Text -> "text"
    Thinking -> "thinking"
  }
}

pub fn parse_kind(name: String) -> Result(OutputKind, Nil) {
  case name {
    "text" -> Ok(Text)
    "thinking" -> Ok(Thinking)
    _ -> Error(Nil)
  }
}

/// Segment identity and recovery metadata stored on a spilled `.meta` file.
pub type SegmentOrigin {
  SegmentOrigin(
    run_id: String,
    message_id: String,
    kind: OutputKind,
    order: Int,
    high_water: Int,
    recoverable: Bool,
  )
}

/// Inline text segment persisted in a session recovery draft.
pub type DraftSegment {
  DraftSegment(message_id: String, order: Int, text: String)
}

/// Per-session recovery draft stored under `<home>/active-output`.
pub type Draft {
  Draft(run_id: String, high_water: Int, segments: List(DraftSegment))
}

/// Decoded metadata for an existing spill file belonging to a session.
pub type SpillMeta {
  SpillMeta(
    id: String,
    run_id: String,
    message_id: String,
    /// None for a file whose stored kind is not one albedo writes.
    kind: Option(OutputKind),
    order: Int,
    high_water: Int,
    recoverable: Bool,
  )
}

/// Make a new content id for `session` with its recovery origin.
pub fn create(
  home: String,
  session: String,
  origin: SegmentOrigin,
) -> Result(String, String) {
  guarded(fn() {
    locked(home, fn() {
      ensure_directory(home)
      case meta_count(home) < meta_limit {
        True -> Nil
        False -> {
          cleanup(home, albedo_clock.system_ms())
          let assert True = meta_count(home) < meta_limit
          Nil
        }
      }
      let id = digest.hex(crypto.strong_random_bytes(16))
      save(
        meta_path(home, id),
        new_meta(session, process.self(), instance(), 0, origin),
      )
      case
        write_file_modes(data_path(home, id), <<>>, [atom("exclusive")]) == ok()
      {
        True -> {
          let assert True = change_mode(data_path(home, id), 0o600) == ok()
          Ok(id)
        }
        False -> {
          let _ = delete(meta_path(home, id))
          panic as "active output data not made"
        }
      }
    })
  })
}

fn ensure_directory(home: String) -> Nil {
  let directory = directory(home)
  let made = make_dir(directory)
  case made == ok(), error_reason(made) == atom.to_dynamic(atom("eexist")) {
    True, _ -> {
      let assert True = change_mode(directory, 0o700) == ok()
      Nil
    }
    False, True -> {
      let assert True = is_dir(directory)
      Nil
    }
    False, False -> panic as "active output directory not made"
  }
}

fn meta_count(home: String) -> Int {
  let assert Ok(names) = list_dir(directory(home))
  list.count(names, fn(name) { extension(name) == ".meta" })
}

/// Store the bytes of `text` beyond what is already stored at `offset`. A
/// capture can flush its pending buffer without returning replacement actor
/// state, so a repeated prefix is skipped.
pub fn append(
  home: String,
  id: String,
  offset: Int,
  text: String,
) -> Result(Nil, String) {
  let text = bit_array.from_string(text)
  case text {
    <<>> -> Ok(Nil)
    _ ->
      guarded(fn() {
        locked(home, fn() {
          let assert True = valid_id(id)
          let existing = file_size(data_path(home, id))
          let assert True = existing >= offset
          let skip = int.max(0, existing - offset)
          let length = bit_array.byte_size(text)
          case skip >= length {
            True -> Ok(Nil)
            False -> {
              let assert Ok(suffix) = bit_array.slice(text, skip, length - skip)
              let size = bit_array.byte_size(suffix)
              let current = usage(home)
              let base = case current + size <= disk {
                True -> current
                False -> {
                  cleanup(home, albedo_clock.system_ms())
                  usage(home)
                }
              }
              let reserved = base + size
              let assert True = reserved <= disk
              save(usage_path(home), reserved)
              case
                write_file_modes(data_path(home, id), suffix, [
                  atom("append"),
                  atom("binary"),
                ])
                == ok()
              {
                True -> Ok(Nil)
                False -> {
                  let after = file_size(data_path(home, id))
                  save(usage_path(home), base + after - existing)
                  panic as "active output not appended"
                }
              }
            }
          }
        })
      })
  }
}

/// Keep `id` readable for `session` for the lease period.
pub fn lease(home: String, session: String, id: String) -> Result(Nil, String) {
  lease_at(home, session, id, albedo_clock.system_ms())
}

/// `lease` at wall-clock time `now`, in milliseconds. Every expiry decision
/// in this module has such a variant, so a test can step past the 15-minute
/// lease without waiting; the daemon calls the plain names.
pub fn lease_at(
  home: String,
  session: String,
  id: String,
  now: Int,
) -> Result(Nil, String) {
  guarded(fn() {
    locked(home, fn() {
      let meta = metadata(home, id)
      let assert True = meta_session(meta) == session
      save(meta_path(home, id), map_put(atom("expires"), now + lease_ms, meta))
      Ok(Nil)
    })
  })
}

/// The owner is done with `id`. A leased content stays until its lease ends.
/// Otherwise it goes now.
pub fn release(home: String, id: String) -> Nil {
  release_at(home, id, albedo_clock.system_ms())
}

/// `release` at wall-clock time `now`.
pub fn release_at(home: String, id: String, now: Int) -> Nil {
  let _ =
    albedo_protect.attempt(fn() {
      locked(home, fn() { release_unlocked(home, id, now) })
    })
  Nil
}

fn release_unlocked(home: String, id: String, now: Int) -> Nil {
  let meta = metadata(home, id)
  case meta_expires(meta) > now {
    True -> {
      let updated =
        meta
        |> map_put(atom("owner"), atom.to_dynamic(atom("none")), _)
        |> map_put(atom("recoverable"), False, _)
      save(meta_path(home, id), updated)
    }
    False -> delete_content(home, id)
  }
}

/// Why a stored output cannot be read back.
pub type ReadFailure {
  /// Its lease ended, or it belongs to another session.
  Expired
  /// `offset` falls inside a character, so no page starts there.
  InsideCharacter
  Unreadable
}

/// At most `limit` bytes of `id` from `offset`, ending on a UTF-8 boundary
/// and not past `cutoff`: the text, where it ends, and whether that is the
/// cutoff.
pub fn read(
  home: String,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
  cutoff: Int,
) -> Result(#(String, Int, Bool), ReadFailure) {
  read_at(home, session, id, offset, limit, cutoff, albedo_clock.system_ms())
}

/// `read` at wall-clock time `now`.
pub fn read_at(
  home: String,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
  cutoff: Int,
  now: Int,
) -> Result(#(String, Int, Bool), ReadFailure) {
  let outcome =
    albedo_protect.attempt(fn() {
      let assert True = valid_id(id)
      let assert True = offset >= 0 && offset <= cutoff
      let assert True = limit > 0 && limit <= read_limit
      let opened =
        locked(home, fn() {
          use meta <- result.try(read_metadata(home, id))
          case meta_session(meta) == session && meta_expires(meta) > now {
            False -> Error(Expired)
            True -> {
              let assert True = cutoff <= file_size(data_path(home, id))
              let assert Ok(file) =
                open(data_path(home, id), [Read, Binary, Raw])
              Ok(file)
            }
          }
        })
      use file <- result.try(opened)
      let answer = pread(file, offset, int.min(limit + 4, cutoff - offset))
      let _ = close(file)
      let bytes = case answer == atom.to_dynamic(atom("eof")) {
        True -> ""
        False -> {
          let assert Ok(bytes) =
            decode.run(answer, decode.at([1], text_bytes()))
          bytes
        }
      }
      // The store holds whole characters, so only an offset inside one
      // starts on a continuation byte.
      case
        http_api.content_slice(
          bytes,
          0,
          int.min(limit, string.code_unit_size(bytes)),
        )
      {
        Ok(#(text, next, _)) ->
          Ok(#(text, offset + next, offset + next == cutoff))
        Error(_) -> Error(InsideCharacter)
      }
    })
  case outcome {
    Ok(Ok(slice)) -> Ok(slice)
    Ok(Error(failure)) -> Error(failure)
    Error(_) -> Error(Unreadable)
  }
}

/// The first sweep after start removes unheld expired files (keeping
/// recoverable spills within `lease_ms`) and recounts usage. Later sweeps
/// filter outside the lock and recheck inside it.
pub fn maintenance(home: String) -> Nil {
  maintenance_at(home, albedo_clock.system_ms())
}

/// `maintenance` at wall-clock time `now`.
pub fn maintenance_at(home: String, now: Int) -> Nil {
  let recovered = #(atom("albedo_active_output"), atom("recovered"), home)
  let _ =
    albedo_protect.attempt(fn() {
      case get_recovered(recovered, False) {
        False ->
          locked(home, fn() {
            cleanup(home, now)
            case is_dir(directory(home)) {
              True -> save(usage_path(home), disk_bytes(home))
              False -> Nil
            }
            let _ = put_recovered(recovered, True)
            Nil
          })
        True ->
          case list_dir(directory(home)) {
            Ok(names) ->
              list.each(names, fn(name) {
                let _ =
                  albedo_protect.attempt(fn() {
                    case removable(home, name, now) {
                      True ->
                        locked(home, fn() { cleanup_file(home, name, now) })
                      False -> Nil
                    }
                  })
                Nil
              })
            Error(_) -> Nil
          }
      }
    })
  Nil
}

/// Writes `draft` to `<home>/active-output/draft-<session>.json` under the
/// session's draft lock.
pub fn save_draft(
  home: String,
  session: String,
  draft: Draft,
) -> Result(Nil, String) {
  case valid_session(session) {
    False -> Error(unavailable)
    True ->
      guarded(fn() {
        draft_locked(home, session, fn() {
          ensure_directory(home)
          let encoded =
            json.object([
              #("run_id", json.string(draft.run_id)),
              #("high_water", json.int(draft.high_water)),
              #("created", json.int(albedo_clock.system_ms())),
              #("instance", json.string(instance_hex())),
              #("owner", json.string(pid_string(process.self()))),
              #(
                "segments",
                json.array(draft.segments, fn(segment) {
                  json.object([
                    #("message_id", json.string(segment.message_id)),
                    #("order", json.int(segment.order)),
                    #("text", json.string(segment.text)),
                  ])
                }),
              ),
            ])
            |> json.to_string
          save_bytes(draft_path(home, session), bit_array.from_string(encoded))
          Ok(Nil)
        })
      })
  }
}

/// Reads the saved recovery draft for `session`, if present and valid.
pub fn load_draft(home: String, session: String) -> Option(Draft) {
  case valid_session(session) {
    False -> None
    True ->
      albedo_protect.attempt(fn() {
        draft_locked(home, session, fn() {
          case read_file(draft_path(home, session)) {
            Ok(bytes) -> decode_draft(bytes)
            Error(_) -> None
          }
        })
      })
      |> result.unwrap(None)
  }
}

/// Deletes any saved recovery draft for `session`.
pub fn clear_draft(home: String, session: String) -> Nil {
  let _ =
    albedo_protect.attempt(fn() {
      case valid_session(session) {
        False -> Nil
        True ->
          draft_locked(home, session, fn() {
            let _ = delete(draft_path(home, session))
            Nil
          })
      }
    })
  Nil
}

/// Returns every decodable `.meta` belonging to `session`, skipping corrupt or
/// foreign-node legacy files.
pub fn list_session_metas(home: String, session: String) -> List(SpillMeta) {
  albedo_protect.attempt(fn() {
    locked(home, fn() {
      case list_dir(directory(home)) {
        Error(_) -> []
        Ok(names) ->
          list.filter_map(names, fn(name) {
            case extension(name) == ".meta" {
              False -> Error(Nil)
              True -> read_spill_meta(home, rootname(name), session)
            }
          })
      }
    })
  })
  |> result.unwrap([])
}

fn read_spill_meta(
  home: String,
  id: String,
  session: String,
) -> Result(SpillMeta, Nil) {
  case albedo_protect.attempt(fn() { metadata(home, id) }) {
    Error(_) -> Error(Nil)
    Ok(meta) ->
      case meta_session(meta) == session {
        False -> Error(Nil)
        True ->
          Ok(SpillMeta(
            id: id,
            run_id: meta_string(atom("run_id"), meta, ""),
            message_id: meta_string(atom("message_id"), meta, id),
            kind: meta_string(atom("kind"), meta, "")
              |> parse_kind
              |> option.from_result,
            order: meta_int(atom("order"), meta, 0),
            high_water: meta_int(atom("high_water"), meta, -1),
            recoverable: meta_bool(atom("recoverable"), meta, False),
          ))
      }
  }
}

/// Reads the whole `.data` file for `id`, trimming any torn trailing UTF-8 sequence.
pub fn read_all(home: String, id: String) -> String {
  albedo_protect.attempt(fn() {
    locked(home, fn() {
      case read_file(data_path(home, id)) {
        Error(_) -> ""
        Ok(bytes) -> decode_valid_utf8(bytes, 3)
      }
    })
  })
  |> result.unwrap("")
}

/// Clears the draft and releases `ids` plus any recoverable metas for `session`.
pub fn finish_recovery(
  home: String,
  session: String,
  ids: List(String),
) -> Nil {
  clear_draft(home, session)
  let extra =
    list_session_metas(home, session)
    |> list.filter_map(fn(meta) {
      case meta.recoverable {
        True -> Ok(meta.id)
        False -> Error(Nil)
      }
    })
  let _ =
    albedo_protect.attempt(fn() {
      locked(home, fn() {
        list.unique(list.append(ids, extra))
        |> list.each(fn(id) {
          let _ =
            albedo_protect.attempt(fn() {
              release_unlocked(home, id, albedo_clock.system_ms())
            })
          Nil
        })
      })
    })
  Nil
}

/// Remove every content of `session`.
pub fn revoke(home: String, session: String) -> Nil {
  clear_draft(home, session)
  let _ =
    albedo_protect.attempt(fn() {
      locked(home, fn() {
        case list_dir(directory(home)) {
          Error(_) -> Nil
          Ok(names) ->
            list.each(names, fn(name) {
              case extension(name) == ".meta" {
                False -> Nil
                True -> {
                  let id = rootname(name)
                  let _ =
                    albedo_protect.attempt(fn() {
                      case meta_session(metadata(home, id)) == session {
                        True -> delete_content(home, id)
                        False -> Nil
                      }
                    })
                  Nil
                }
              }
            })
        }
      })
    })
  Nil
}

// ---- cleanup --------------------------------------------------------------------

fn cleanup(home: String, now: Int) -> Nil {
  case list_dir(directory(home)) {
    Ok(names) ->
      list.each(names, fn(name) {
        let _ = albedo_protect.attempt(fn() { cleanup_file(home, name, now) })
        Nil
      })
    Error(_) -> Nil
  }
}

/// Whether nothing holds `name`: an undecodable or expired `.meta`, a `.data`
/// without its `.meta`, an expired unheld draft, or a temporary file.
fn removable(home: String, name: String, now: Int) -> Bool {
  case extension(name) {
    ".meta" -> {
      let id = rootname(name)
      case albedo_protect.attempt(fn() { metadata(home, id) }) {
        Error(_) -> True
        Ok(meta) -> {
          let alive =
            map_get(atom("instance"), meta, atom.to_dynamic(atom("none")))
            == instance()
            && owner_alive(map_get_strict(atom("owner"), meta))
          let keep_recoverable =
            meta_bool(atom("recoverable"), meta, False)
            && spill_fresh(data_path(home, id), meta, now)
          !alive && !keep_recoverable && meta_expires(meta) <= now
        }
      }
    }
    ".data" -> {
      let id = rootname(name)
      let assert True = valid_id(id)
      !is_file(meta_path(home, id))
    }
    ".json" ->
      case string.starts_with(name, "draft-") {
        False -> False
        True ->
          case read_file(join(directory(home), name)) {
            Ok(bytes) -> draft_removable(bytes, now)
            Error(_) -> True
          }
      }
    ".tmp" -> True
    _ -> False
  }
}

fn spill_fresh(path: String, meta: Dynamic, now: Int) -> Bool {
  case disk.info(path) {
    Ok(info) if info.size > 0 ->
      info.modified_seconds + lease_ms / 1000 > now / 1000
    _ -> meta_int(atom("created"), meta, 0) + lease_ms > now
  }
}

fn cleanup_file(home: String, name: String, now: Int) -> Nil {
  case removable(home, name, now) {
    False -> Nil
    True ->
      case extension(name) {
        ".tmp" | ".json" -> {
          let _ = delete(join(directory(home), name))
          Nil
        }
        _ -> delete_content(home, rootname(name))
      }
  }
}

fn delete_content(home: String, id: String) -> Nil {
  let bytes = case read_file_info(data_path(home, id)) {
    Ok(info) -> info_size(info)
    Error(_) -> 0
  }
  let total = usage(home)
  let deleted = delete(data_path(home, id))
  case
    deleted == ok(),
    error_reason(deleted) == atom.to_dynamic(atom("enoent"))
  {
    True, _ -> save(usage_path(home), int.max(0, total - bytes))
    False, True -> Nil
    False, False -> panic as "active output data not deleted"
  }
  let deleted = delete(meta_path(home, id))
  case
    deleted == ok() || error_reason(deleted) == atom.to_dynamic(atom("enoent"))
  {
    True -> Nil
    False -> panic as "active output lease not deleted"
  }
}

fn disk_bytes(home: String) -> Int {
  case list_dir(directory(home)) {
    Ok(names) ->
      names
      |> list.filter(fn(name) { extension(name) == ".data" })
      |> list.map(fn(name) {
        case read_file_info(join(directory(home), name)) {
          Ok(info) -> info_size(info)
          Error(_) -> 0
        }
      })
      |> int.sum
    Error(reason) -> {
      let assert True = reason == atom.to_dynamic(atom("enoent"))
      0
    }
  }
}

fn usage(home: String) -> Int {
  case read_file(usage_path(home)) {
    Ok(bytes) -> {
      let assert Ok(total) =
        decode.run(binary_to_term(bytes, [atom("safe")]), decode.int)
      total
    }
    Error(reason) -> {
      let assert True = reason == atom.to_dynamic(atom("enoent"))
      disk_bytes(home)
    }
  }
}

// ---- metadata -------------------------------------------------------------------

fn new_meta(
  session: String,
  owner: Pid,
  instance: Dynamic,
  expires: Int,
  origin: SegmentOrigin,
) -> Dynamic {
  empty_map()
  |> map_put(atom("session"), session, _)
  |> map_put(atom("owner"), term_to_binary(owner), _)
  |> map_put(atom("instance"), instance, _)
  |> map_put(atom("expires"), expires, _)
  |> map_put(atom("created"), albedo_clock.system_ms(), _)
  |> map_put(atom("recoverable"), origin.recoverable, _)
  |> map_put(atom("run_id"), origin.run_id, _)
  |> map_put(atom("message_id"), origin.message_id, _)
  |> map_put(atom("kind"), kind_name(origin.kind), _)
  |> map_put(atom("order"), origin.order, _)
  |> map_put(atom("high_water"), origin.high_water, _)
}

fn metadata(home: String, id: String) -> Dynamic {
  let assert True = valid_id(id)
  let assert Ok(bytes) = read_file(meta_path(home, id))
  binary_to_term(bytes, [atom("safe")])
}

fn read_metadata(home: String, id: String) -> Result(Dynamic, ReadFailure) {
  case read_file(meta_path(home, id)) {
    Ok(bytes) -> Ok(binary_to_term(bytes, [atom("safe")]))
    Error(reason) ->
      case reason == atom.to_dynamic(atom("enoent")) {
        True -> Error(Expired)
        False -> Error(Unreadable)
      }
  }
}

fn meta_session(meta: Dynamic) -> String {
  let assert Ok(session) =
    decode.run(map_get_strict(atom("session"), meta), decode.string)
  session
}

fn meta_expires(meta: Dynamic) -> Int {
  let assert Ok(expires) =
    decode.run(map_get_strict(atom("expires"), meta), decode.int)
  expires
}

fn meta_bool(key: Atom, meta: Dynamic, default: Bool) -> Bool {
  map_get(key, meta, to_dynamic(default))
  |> decode.run(decode.bool)
  |> result.unwrap(default)
}

fn meta_int(key: Atom, meta: Dynamic, default: Int) -> Int {
  map_get(key, meta, to_dynamic(default))
  |> decode.run(decode.int)
  |> result.unwrap(default)
}

fn meta_string(key: Atom, meta: Dynamic, default: String) -> String {
  map_get(key, meta, to_dynamic(default))
  |> decode.run(decode.string)
  |> result.unwrap(default)
}

/// Decodes `owner` only after the caller verified the same VM `instance`, so
/// dead distributed node atoms are never passed to `binary_to_term([safe])`.
fn owner_alive(raw: Dynamic) -> Bool {
  let pid = case decode.run(raw, decode.bit_array) {
    Ok(bytes) -> binary_to_term(bytes, [atom("safe")])
    Error(_) -> raw
  }
  is_pid(pid) && process.is_alive(unsafe_pid(pid))
}

fn decode_valid_utf8(bytes: BitArray, attempts: Int) -> String {
  case bit_array.to_string(bytes) {
    Ok(text) -> text
    Error(_) if attempts > 0 -> {
      let size = bit_array.byte_size(bytes)
      case size > 1 {
        True ->
          case bit_array.slice(bytes, 0, size - 1) {
            Ok(prefix) -> decode_valid_utf8(prefix, attempts - 1)
            Error(_) -> ""
          }
        False -> ""
      }
    }
    Error(_) -> ""
  }
}

fn decode_draft(bytes: BitArray) -> Option(Draft) {
  let decoder = {
    use run_id <- decode.field("run_id", decode.string)
    use high_water <- decode.field("high_water", decode.int)
    use segments <- decode.field(
      "segments",
      decode.list({
        use message_id <- decode.field("message_id", decode.string)
        use order <- decode.field("order", decode.int)
        use text <- decode.field("text", decode.string)
        decode.success(DraftSegment(message_id, order, text))
      }),
    )
    decode.success(Draft(run_id, high_water, segments))
  }
  case bit_array.to_string(bytes) {
    Error(_) -> None
    Ok(raw) -> json.parse(raw, decoder) |> option.from_result
  }
}

fn draft_removable(bytes: BitArray, now: Int) -> Bool {
  let decoder = {
    use created <- decode.field("created", decode.int)
    use inst <- decode.optional_field("instance", "", decode.string)
    use owner <- decode.optional_field("owner", "", decode.string)
    decode.success(#(created, inst, owner))
  }
  case bit_array.to_string(bytes) {
    Error(_) -> True
    Ok(raw) ->
      case json.parse(raw, decoder) {
        Error(_) -> True
        Ok(#(created, inst, owner)) -> {
          let alive =
            inst != "" && inst == instance_hex() && pid_string_alive(owner)
          !alive && created + lease_ms <= now
        }
      }
  }
}

/// Write `value` as an external term through a private temporary file.
fn save(path: String, value: a) -> Nil {
  save_bytes(path, term_to_binary(value))
}

fn save_bytes(path: String, bytes: BitArray) -> Nil {
  let temporary = path <> ".tmp"
  let assert True = write_file(temporary, <<>>) == ok()
  let assert True = change_mode(temporary, 0o600) == ok()
  let assert True = write_file(temporary, bytes) == ok()
  let assert True = rename(temporary, path) == ok()
  Nil
}

/// One rarely installed immutable token distinguishes owner pids across VMs.
fn instance() -> Dynamic {
  let key = #(atom("albedo_active_output"), atom("instance"))
  let none = atom.to_dynamic(atom("none"))
  case get_instance(key, none) {
    found if found == none ->
      trans(#(key, process.self()), fn() {
        case get_instance(key, none) {
          found if found == none -> {
            let id = to_dynamic(crypto.strong_random_bytes(16))
            let _ = put_instance(key, id)
            id
          }
          found -> found
        }
      })
    found -> found
  }
}

// ---- helpers --------------------------------------------------------------------

// Keys are plain tuples, so the lock ids and persistent terms keep the names
// the native module used: `{{albedo_active_output, Home}, Pid}`,
// `{albedo_active_output, instance}` and
// `{albedo_active_output, recovered, Home}`.
type InstanceKey =
  #(Atom, Atom)

type Recovered =
  #(Atom, Atom, String)

fn locked(home: String, run: fn() -> a) -> a {
  trans(#(#(atom("albedo_active_output"), home), process.self()), run)
}

fn draft_locked(home: String, session: String, run: fn() -> a) -> a {
  trans(
    #(#(atom("albedo_active_output_draft"), home, session), process.self()),
    run,
  )
}

fn instance_hex() -> String {
  case decode.run(instance(), decode.bit_array) {
    Ok(bytes) -> bit_array.base16_encode(bytes)
    Error(_) -> ""
  }
}

fn pid_string(pid: Pid) -> String {
  charlist_to_binary(erl_pid_to_list(pid))
}

fn pid_string_alive(text: String) -> Bool {
  case text == "" {
    True -> False
    False ->
      case
        albedo_protect.attempt(fn() {
          erl_list_to_pid(binary_to_charlist(text))
        })
      {
        Ok(pid) -> process.is_alive(pid)
        Error(_) -> False
      }
  }
}

fn guarded(run: fn() -> Result(a, String)) -> Result(a, String) {
  case albedo_protect.attempt(run) {
    Ok(result) -> result
    Error(_) -> Error(unavailable)
  }
}

fn directory(home: String) -> String {
  join(home, "active-output")
}

fn data_path(home: String, id: String) -> String {
  join(directory(home), id <> ".data")
}

fn meta_path(home: String, id: String) -> String {
  join(directory(home), id <> ".meta")
}

fn usage_path(home: String) -> String {
  join(directory(home), "usage.etf")
}

fn draft_path(home: String, session: String) -> String {
  join(directory(home), "draft-" <> session <> ".json")
}

fn valid_session(session: String) -> Bool {
  session != ""
  && !string.contains(session, "/")
  && !string.contains(session, "..")
}

fn valid_id(id: String) -> Bool {
  string.code_unit_size(id) == 32
  && list.all(string.to_graphemes(id), fn(character) {
    string.contains("0123456789abcdef", character)
  })
}

fn file_size(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  info_size(info)
}

/// Field 1 of OTP's `#file_info{}` record.
fn info_size(info: Dynamic) -> Int {
  let assert Ok(size) = decode.run(info, decode.at([1], decode.int))
  size
}

fn text_bytes() -> decode.Decoder(String) {
  decode.bit_array |> decode.map(unsafe_text)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom("ok"))
}

fn atom(name: String) -> Atom {
  atom.create(name)
}

/// `Reason` of `{error, Reason}`, or the answer itself.
fn error_reason(answer: Dynamic) -> Dynamic {
  decode.run(answer, decode.at([1], decode.dynamic)) |> result.unwrap(answer)
}

type File

type Mode {
  Read
  Binary
  Raw
}

@external(erlang, "global", "trans")
fn trans(id: #(key, Pid), run: fn() -> a) -> a

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "extension")
fn extension(name: String) -> String

@external(erlang, "filename", "rootname")
fn rootname(name: String) -> String

@external(erlang, "file", "list_dir")
fn list_dir_raw(directory: String) -> Result(List(Dynamic), Dynamic)

fn list_dir(directory: String) -> Result(List(String), Dynamic) {
  list_dir_raw(directory) |> result.map(list.map(_, characters_to_binary))
}

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(name: Dynamic) -> String

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file_modes(path: String, bytes: BitArray, modes: List(Atom)) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "pread")
fn pread(file: File, offset: Int, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close(file: File) -> Dynamic

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(Atom)) -> Dynamic

@external(erlang, "maps", "new")
fn empty_map() -> Dynamic

@external(erlang, "maps", "put")
fn map_put(key: Atom, value: a, map: Dynamic) -> Dynamic

@external(erlang, "maps", "get")
fn map_get(key: Atom, map: Dynamic, default: Dynamic) -> Dynamic

@external(erlang, "maps", "get")
fn map_get_strict(key: Atom, map: Dynamic) -> Dynamic

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

@external(erlang, "erlang", "pid_to_list")
fn erl_pid_to_list(pid: Pid) -> Dynamic

@external(erlang, "erlang", "list_to_pid")
fn erl_list_to_pid(text: Dynamic) -> Pid

@external(erlang, "unicode", "characters_to_binary")
fn charlist_to_binary(chars: Dynamic) -> String

@external(erlang, "unicode", "characters_to_list")
fn binary_to_charlist(text: String) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_pid(value: Dynamic) -> Pid

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_text(bytes: BitArray) -> String

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "persistent_term", "get")
fn get_recovered(key: Recovered, default: Bool) -> Bool

@external(erlang, "persistent_term", "put")
fn put_recovered(key: Recovered, value: Bool) -> Dynamic

@external(erlang, "persistent_term", "get")
fn get_instance(key: InstanceKey, default: Dynamic) -> Dynamic

@external(erlang, "persistent_term", "put")
fn put_instance(key: InstanceKey, value: Dynamic) -> Dynamic
