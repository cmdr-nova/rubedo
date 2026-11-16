//// Model lists the provider catalogs fetch, cached by the host so no catalog
//// keeps a cache of its own (robot-docs/models.md, "model lists").
////
//// The ids each catalog fetches are saved per owner and key in
//// `$ALBEDO_HOME/model-lists`. A saved list answers at once, also after a
//// restart, and is refetched behind the caller once older than
//// `listed_ttl_ms`. A list never fetched before is waited on for at most
//// `first_wait_ms`. Its fetch goes on and saves the answer when it lands.
//// One fetch runs per entry, and a failed one keeps the saved list. Every
//// period except the fetch limit is divided by `ALBEDO_TEST_TIME_SCALE`.

import albedo/harness/sdk/http
import albedo/harness/sdk/settings
import albedo/openai_api/catalog
import albedo_clock
import albedo_file
import albedo_http/buffered
import albedo_process/registry.{type Registry}
import albedo_protect
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/json
import gleam/list
import gleam/result
import gleam/string

const directory = "model-lists"

const listed_ttl_ms = 300_000

/// A slow failure is not asked again for a minute. A fast one (no sign-in
/// yet) is asked again soon, so a sign-in shows its list on the next listing.
const failed_ttl_ms = 60_000

const fast_failure_ms = 1000

const fast_failed_ttl_ms = 2000

const first_wait_unscaled_ms = 8000

/// A fetch still running after this is stopped and counts as failed. This
/// limit is not scaled.
const fetch_limit_ms = 55_000

/// A list in use is refetched every few minutes. One untouched this long
/// belongs to a key or endpoint no longer listed, and a save removes it.
const unused_ms = 2_592_000_000

type Fetch =
  fn() -> Result(List(String), String)

/// GET `endpoint`'s OpenAI-compatible `/models` list through `sdk/http`, so
/// the caller's route applies, with `key` as a bearer token when there is
/// one. Answers the status and body; the provider keeps its credentials and
/// its policy for each status, and reads ids with `catalog.ids`.
pub fn fetch(
  endpoint: String,
  key: String,
  agent: String,
  timeout_ms: Int,
) -> Result(#(Int, BitArray), String) {
  let headers = case key {
    "" -> []
    key -> [#("authorization", "Bearer " <> key)]
  }
  http.get(
    catalog.root(endpoint) <> "/models",
    list.append(headers, [
      #("accept", "application/json"),
      #("user-agent", agent),
    ]),
    buffered.Timeouts(timeout_ms, 5000),
  )
}

/// The ids to show for a remote list: the saved one at once, refetched in the
/// background once 5 minutes old; the first fetch, waited on for at most 8s;
/// or `fallback` while neither exists. `key` is hashed, never stored.
pub fn ids(
  owner: String,
  key: String,
  fetch: Fetch,
  fallback: List(String),
) -> List(String) {
  let entry = entry(owner, key)
  let saved = saved_entry(entry)
  case fresh(entry), saved {
    Ok(Ok(ids)), _ -> ids
    Ok(_), Ok(ids) -> ids
    Ok(_), Error(Nil) -> fallback
    Error(Nil), Ok(ids) -> {
      let _ = fetcher(entry, owner, fetch)
      ids
    }
    Error(Nil), Error(Nil) ->
      first(entry, fetcher(entry, owner, fetch), fallback)
  }
}

/// Fetches now and waits for the answer, which is saved like any other.
pub fn refetch(
  owner: String,
  key: String,
  fetch: Fetch,
) -> Result(List(String), String) {
  let entry = entry(owner, key)
  registry.forget(fresh_lists(), Listed(entry))
  let monitor = process.monitor(fetcher(entry, owner, fetch))
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(fetch_limit_ms + 1000)
  process.demonitor_process(monitor)
  case fresh(entry) {
    Ok(result) -> result
    Error(Nil) -> Error("the model list fetch did not finish")
  }
}

/// The list last fetched for `owner` and `key`, without reaching the network.
pub fn saved(owner: String, key: String) -> Result(List(String), Nil) {
  saved_entry(entry(owner, key))
}

/// How long `ids` waits on a first fetch, in milliseconds (8 s, scaled by
/// ALBEDO_TEST_TIME_SCALE).
pub fn first_wait_ms() -> Int {
  albedo_clock.delay_ms(first_wait_unscaled_ms)
}

/// Whether `ids` answers without waiting on a first fetch: a list was saved,
/// or a recent answer is known.
pub fn ready(owner: String, key: String) -> Bool {
  let entry = entry(owner, key)
  result.is_ok(fresh(entry)) || result.is_ok(saved_entry(entry))
}

fn first(entry: String, fetcher: Pid, fallback: List(String)) -> List(String) {
  let monitor = process.monitor(fetcher)
  let finished =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(first_wait_ms())
  case finished {
    Ok(Nil) ->
      case fresh(entry) {
        Ok(Ok(ids)) -> ids
        _ -> fallback
      }
    Error(Nil) -> {
      process.demonitor_process(monitor)
      // Later callers answer from the fallback too instead of each waiting.
      remember(entry, failed_ttl_ms, Error("still fetching"))
      fallback
    }
  }
}

fn entry(owner: String, key: String) -> String {
  crypto.hash(
    crypto.Sha256,
    bit_array.concat([
      bit_array.from_string(owner),
      <<0>>,
      bit_array.from_string(key),
    ]),
  )
  |> bit_array.base16_encode
  |> string.lowercase
}

/// The registry keys. A bare `Listed` entry holds the latest answer.
type Key {
  Listed(entry: String)
  Saved(entry: String)
  Asking(entry: String)
  TableReady
}

/// A remembered answer and the monotonic time it lapses, the term
/// `{fresh, Until, Result}` that the expiry sweep matches.
type Fresh {
  Fresh(until: Int, result: Result(List(String), String))
}

/// The registry table, the atom `albedo_model_lists`, for the ETS calls this
/// module makes on it directly.
type Table {
  AlbedoModelLists
}

/// The same table read as remembered answers, under `Listed` keys.
fn fresh_lists() -> Registry(Key, Fresh) {
  registry.new(atom.create("albedo_model_lists"))
}

/// The same table read as saved lists, under `Saved` keys.
fn saved_lists() -> Registry(Key, Result(List(String), Nil)) {
  registry.new(atom.create("albedo_model_lists"))
}

/// The same table under the `TableReady` key, registered only to create the
/// table the claims need.
fn table_ready() -> Registry(Key, Bool) {
  registry.new(atom.create("albedo_model_lists"))
}

fn fresh(entry: String) -> Result(Result(List(String), String), Nil) {
  let now = albedo_clock.monotonic_ms()
  use found <- result.try(registry.lookup(fresh_lists(), Listed(entry)))
  let Fresh(until, result) = found
  case until > now {
    True -> Ok(result)
    False -> Error(Nil)
  }
}

/// `ttl_ms` is unscaled. `remember_for` takes milliseconds already scaled.
fn remember(
  entry: String,
  ttl_ms: Int,
  result: Result(List(String), String),
) -> Nil {
  remember_for(entry, albedo_clock.delay_ms(ttl_ms), result)
}

fn remember_for(
  entry: String,
  milliseconds: Int,
  result: Result(List(String), String),
) -> Nil {
  let now = albedo_clock.monotonic_ms()
  registry.register(
    fresh_lists(),
    Listed(entry),
    Fresh(now + milliseconds, result),
  )
  let any = atom.create("_")
  let until = atom.create("$1")
  let _ =
    select_delete(AlbedoModelLists, [
      #(
        #(any, #(atom.create("fresh"), until, any)),
        [
          #(atom.create("=<"), until, now),
        ],
        [True],
      ),
    ])
  Nil
}

/// The saved list, read from disk once and then from memory. The first read
/// after a restart also restores how fresh the list is.
fn saved_entry(entry: String) -> Result(List(String), Nil) {
  case registry.lookup(saved_lists(), Saved(entry)) {
    Ok(saved) -> saved
    Error(Nil) -> {
      let saved = case read_saved(path(entry)) {
        Ok(#(listed, fetched)) -> {
          let left =
            albedo_clock.delay_ms(listed_ttl_ms)
            - { albedo_clock.system_ms() - fetched }
          case fresh(entry), left > 0 {
            Error(Nil), True -> remember_for(entry, left, Ok(listed))
            _, _ -> Nil
          }
          Ok(listed)
        }
        Error(Nil) -> Error(Nil)
      }
      registry.register(saved_lists(), Saved(entry), saved)
      saved
    }
  }
}

/// The saved ids, skipping any that are not strings, and when they were
/// fetched.
fn read_saved(path: String) -> Result(#(List(String), Int), Nil) {
  use bytes <- result.try(albedo_file.read(path))
  let saved = {
    use ids <- decode.field("ids", decode.list(decode.dynamic))
    use fetched <- decode.field("fetched", decode.int)
    decode.success(#(
      list.filter_map(ids, fn(id) { decode.run(id, decode.string) }),
      fetched,
    ))
  }
  json.parse_bits(bytes, saved) |> result.replace_error(Nil)
}

fn save(entry: String, owner: String, ids: List(String)) -> Nil {
  let saved =
    json.object([
      #("fetched", json.int(albedo_clock.system_ms())),
      #("ids", json.array(ids, json.string)),
      #("owner", json.string(owner)),
    ])
    |> json.to_string
  let _ =
    albedo_file.write_private(
      albedo_file.join(dirname(path(entry)), entry <> ".json"),
      <<saved:utf8>>,
    )
  registry.register(saved_lists(), Saved(entry), Ok(ids))
  let listed = charlist.from_string(dirname(path(entry)))
  wildcard(join_charlist([listed, charlist.from_string("*.json")]))
  |> list.each(fn(saved_file) {
    case stale(saved_file) {
      True -> {
        let _ = delete_file(saved_file)
        Nil
      }
      False -> Nil
    }
  })
}

/// Whether a saved list is not a regular file modified within `unused_ms`.
fn stale(path: Charlist) -> Bool {
  let modified = {
    use info <- result.try(
      read_file_info(path, [Time(Posix)]) |> result.replace_error(Nil),
    )
    let regular = {
      use kind <- decode.field(2, atom.decoder())
      use mtime <- decode.field(5, decode.int)
      case kind == atom.create("regular") {
        True -> decode.success(mtime)
        False -> decode.failure(mtime, "regular file")
      }
    }
    decode.run(info, regular) |> result.replace_error(Nil)
  }
  case modified {
    Ok(seconds) -> albedo_clock.system_ms() - seconds * 1000 >= unused_ms
    Error(Nil) -> True
  }
}

fn path(entry: String) -> String {
  join([settings.home(), directory, entry <> ".json"])
}

/// The process fetching this entry: the one already fetching, or a new one
/// that records the answer, clears its claim and exits.
fn fetcher(entry: String, owner: String, fetch: Fetch) -> Pid {
  let claim = Asking(entry)
  // Registering any key creates the table that the claim below needs.
  registry.register(table_ready(), TableReady, True)
  case ets_lookup(AlbedoModelLists, claim) {
    [#(_, asking), ..] ->
      case process.is_alive(asking) {
        True -> asking
        False -> {
          let _ = delete_object(AlbedoModelLists, #(claim, asking))
          fetcher(entry, owner, fetch)
        }
      }
    [] -> start_fetcher(claim, entry, owner, fetch)
  }
}

fn start_fetcher(
  claim: Key,
  entry: String,
  owner: String,
  fetch: Fetch,
) -> Pid {
  let go = reference_tag(reference.new())
  let started =
    process.spawn_unlinked(fn() {
      process.receive_forever(process.unsafely_create_subject(
        process.self(),
        go,
      ))
      let recorded =
        albedo_protect.attempt(fn() { record(entry, owner, fetch) })
      let _ = ets_delete(AlbedoModelLists, claim)
      case recorded {
        Ok(Nil) -> Nil
        Error(crash) -> panic as crash
      }
    })
  case insert_new(AlbedoModelLists, #(claim, started)) {
    True -> {
      process.send(process.unsafely_create_subject(started, go), Nil)
      started
    }
    False -> {
      process.kill(started)
      fetcher(entry, owner, fetch)
    }
  }
}

/// Fetches once and remembers the answer, saving a list.
fn record(entry: String, owner: String, fetch: Fetch) -> Nil {
  let started = albedo_clock.monotonic_ms()
  let result = bounded(fetch)
  let ttl = case albedo_clock.monotonic_ms() - started < fast_failure_ms {
    True -> fast_failed_ttl_ms
    False -> failed_ttl_ms
  }
  case result {
    Ok(ids) -> {
      save(entry, owner, ids)
      remember(entry, listed_ttl_ms, Ok(ids))
    }
    Error(reason) -> remember(entry, ttl, Error(reason))
  }
}

/// Runs `fetch` in its own process for at most `fetch_limit_ms`.
fn bounded(fetch: Fetch) -> Result(List(String), String) {
  let answers: Subject(Result(List(String), String)) = process.new_subject()
  let worker = process.spawn_unlinked(fn() { process.send(answers, fetch()) })
  let monitor = process.monitor(worker)
  let answer =
    process.new_selector()
    |> process.select(answers)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("the model list fetch failed")
    })
    |> process.selector_receive(fetch_limit_ms)
  process.demonitor_process(monitor)
  case answer {
    Ok(answer) -> answer
    Error(Nil) -> {
      process.kill(worker)
      Error("the model list fetch timed out")
    }
  }
}

type FileInfoOption {
  Time(TimeKind)
}

type TimeKind {
  Posix
}

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Table, key: Key) -> List(#(Key, Pid))

@external(erlang, "ets", "insert_new")
fn insert_new(table: Table, object: #(Key, Pid)) -> Bool

@external(erlang, "ets", "delete_object")
fn delete_object(table: Table, object: #(Key, Pid)) -> Bool

@external(erlang, "ets", "delete")
fn ets_delete(table: Table, key: Key) -> Bool

@external(erlang, "ets", "select_delete")
fn select_delete(
  table: Table,
  match_spec: List(
    #(#(Atom, #(Atom, Atom, Atom)), List(#(Atom, Atom, Int)), List(Bool)),
  ),
) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn reference_tag(reference: Reference) -> Dynamic

@external(erlang, "filename", "join")
fn join(parts: List(String)) -> String

@external(erlang, "filename", "join")
fn join_charlist(parts: List(Charlist)) -> Charlist

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "filelib", "wildcard")
fn wildcard(pattern: Charlist) -> List(Charlist)

@external(erlang, "file", "read_file_info")
fn read_file_info(
  path: Charlist,
  options: List(FileInfoOption),
) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "delete")
fn delete_file(path: Charlist) -> Dynamic
