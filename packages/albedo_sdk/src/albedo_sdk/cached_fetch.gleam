//// The one bounded fetch every url-backed cache shares: the models.dev
//// catalog and the cache-ttl table. It fetches https or loopback http urls
//// only. A stale cache gets one background refresh at a time per cache
//// path. An explicit reload reports its failure. The write is committed by a
//// rename that a failed fetch never reaches.
////
//// `what` labels every error so each caller keeps its wording. `accept`
//// validates the body, and may trim it, under its own size cap before
//// anything is committed. `after` runs once the cache file has been replaced,
//// for the caller's own derived state.

import albedo_file
import albedo_http/buffered
import albedo_process/once
import albedo_sdk/credential_store
import albedo_sdk/network_context
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string

const fetch_timeout_ms = 30_000

/// Starts a background fetch of `url` into `cache` when the cache is missing
/// or older than `max_age_ms`. At most one fetch runs per cache path. A
/// refresh that is already running is not queued again.
pub fn refresh(
  cache: String,
  url: String,
  max_age_ms: Int,
  what: String,
  accept: fn(BitArray) -> Result(BitArray, String),
  after: fn(String) -> Nil,
) -> Nil {
  use <- bool.guard(
    when: !credential_store.stale(cache, max_age_ms)
      || safe_url(url) != Ok(True),
    return: Nil,
  )
  let _started =
    once.start(
      refreshes(),
      cache,
      network_context.carried(fn() {
        let _fetched = fetch_commit(cache, url, what, accept, after)
        Nil
      }),
    )
  Nil
}

fn refreshes() -> once.Once {
  once.new("albedo_sdk/cached_fetch")
}

/// Fetches `url` into `cache` now and reports why it failed.
pub fn reload(
  cache: String,
  url: String,
  what: String,
  accept: fn(BitArray) -> Result(BitArray, String),
  after: fn(String) -> Nil,
) -> Result(Nil, String) {
  case safe_url(url) {
    Ok(True) -> {
      let reply = process.new_subject()
      use worker <- result.try(
        once.start(
          refreshes(),
          cache,
          network_context.carried(fn() {
            process.send(reply, fetch_commit(cache, url, what, accept, after))
          }),
        )
        |> result.replace_error(what <> " refresh already in progress"),
      )
      let monitor = process.monitor(worker)
      let answer =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) {
          // The reply may already be queued if the fetch exited before monitoring.
          process.receive(reply, 0)
          |> result.replace_error(what <> " request failed")
          |> result.flatten
        })
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      answer
    }
    Ok(False) -> Error(what <> " URL must use https or loopback http")
    Error(Nil) -> Error(what <> " URL is invalid")
  }
}

/// Replaces `cache` with `bytes`. A partly written cache must never be
/// readable, so the rename is the commit. The models catalog's in-place
/// retrim rewrites a cached file the same way a fetch would.
pub fn commit(
  cache: String,
  bytes: BitArray,
  what: String,
  after: fn(String) -> Nil,
) -> Result(Nil, String) {
  case albedo_file.write_private(cache, bytes) {
    Ok(Nil) -> {
      after(cache)
      Ok(Nil)
    }
    Error(_) -> Error(what <> " cache could not be written")
  }
}

/// Whether `url` uses https, or plain http on loopback, which keeps tests
/// local. A url that does not parse is an error.
pub fn safe_url(url: String) -> Result(Bool, Nil) {
  let parsed = parse_uri(url)
  let fields = {
    use scheme <- decode.optional_field(
      atom.create("scheme"),
      "",
      decode.string,
    )
    use host <- decode.optional_field(atom.create("host"), "", decode.string)
    decode.success(#(scheme, host))
  }
  use #(scheme, host) <- result.map(
    decode.run(parsed, fields) |> result.replace_error(Nil),
  )
  scheme == "https"
  || scheme == "http"
  && list.contains(["localhost", "127.0.0.1", "::1"], string.lowercase(host))
}

fn fetch_commit(
  cache: String,
  url: String,
  what: String,
  accept: fn(BitArray) -> Result(BitArray, String),
  after: fn(String) -> Nil,
) -> Result(Nil, String) {
  use bytes <- result.try(fetch(url, what, accept))
  commit(cache, bytes, what, after)
}

fn fetch(
  url: String,
  what: String,
  accept: fn(BitArray) -> Result(BitArray, String),
) -> Result(BitArray, String) {
  let headers = [#("user-agent", "albedo"), #("accept", "application/json")]
  case
    buffered.get_validated(
      network_context.connection_options(),
      url,
      headers,
      fetch_timeout_ms,
      fn(target) { safe_url(target) == Ok(True) },
    )
  {
    Ok(buffered.Response(200, _, body)) -> accept(body)
    Ok(buffered.Response(status, _, _)) ->
      Error(what <> " returned HTTP " <> int.to_string(status))
    Error(_) -> Error(what <> " request failed")
  }
}

/// Runs `run` in a fresh process so a large decode's garbage dies with it
/// instead of growing the caller's heap for the rest of its life. The result
/// is copied back, so it must be small. A crash is `what` could not be read.
pub fn isolated(
  what: String,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  let reply = process.new_subject()
  let worker =
    process.spawn_unlinked(
      network_context.carried(fn() { process.send(reply, run()) }),
    )
  let monitor = process.monitor(worker)
  let result =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(what <> " could not be read")
    })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  result
}

/// `uri_string:parse/1`'s map, or its error tuple, which decodes as neither
/// field. Its scheme keeps the url's case, as the check needs.
@external(erlang, "uri_string", "parse")
fn parse_uri(url: String) -> Dynamic
