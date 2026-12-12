//// Anthropic's Files API, and a persistent, account-scoped cache of the
//// pictures a Messages provider has uploaded there, so a request sends each
//// one by file id rather than inline. Short file transactions capture and
//// merge uploads; network work runs outside them. Rejection generations
//// fence stale completion.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_http/buffered
import albedo_model as types
import albedo_process/flag
import albedo_process/memo
import albedo_process/parallel
import albedo_protect
import albedo_sdk/http
import albedo_sdk/network_context
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Where a provider's cache lives: `<name>-files.json` under `home`, with
/// `<name>-files.upload` as its upload slot.
pub type Store {
  Store(home: String, name: String)
}

/// The Files API a provider reaches: its `/v1/files` URL and the headers
/// that authenticate there.
pub type Api {
  Api(url: String, auth: List(#(String, String)))
}

/// A refused or failed Files API call: the status Anthropic answered, when
/// it answered, and what it said.
pub type Failure {
  Failure(status: Option(Int), detail: String)
}

type Entry {
  Entry(id: String, bytes: Int, expires_at: Option(Int))
}

type Cache =
  Dict(String, Dynamic)

/// One immutable projection snapshot, loaded once for a wire request. A later
/// request reloads it; this does not revoke an already assembled request.
pub opaque type Snapshot {
  Snapshot(entries: Dict(String, Entry))
}

/// A rejection generation: a VM-unique integer that never goes to disk.
type Generation =
  Int

/// Longer than any daemon runs, so a generation is kept for its lifetime.
const daemon_lifetime_ms = 3_153_600_000_000

fn generations() -> memo.Memo(Generation) {
  memo.new("albedo_sdk/anthropic_files.generations", decode.int)
}

fn generation_key(store: Store, account: String) -> String {
  json.array([store.home, store.name, account], json.string) |> json.to_string
}

fn cache_path(store: Store) -> String {
  albedo_file.join(store.home, store.name <> "-files.json")
}

/// Upload missing images without holding the cache mutation lock. A busy
/// home-wide upload slot falls back inline after 50 ms instead of queueing
/// behind network work. Each admitted batch has four linked workers.
pub fn ensure(
  store: Store,
  api: Api,
  account: String,
  request: types.Request,
) -> Nil {
  let images =
    request.input
    |> list.flat_map(fn(item) {
      case item {
        types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
        _ -> []
      }
    })
    |> list.filter(fn(image) {
      case types.image_data(image) {
        types.HeldData(_) -> False
        types.InlineData(_) | types.StoredData(..) -> True
      }
    })
  use <- bool.guard(
    when: images == []
      || quarantined(store, account)
      || api.auth == []
      || list.any(api.auth, fn(header) { header.1 == "" }),
    return: Nil,
  )
  let _attempted =
    albedo_protect.attempt(fn() { ensure_missing(store, api, account, images) })
  Nil
}

fn ensure_missing(
  store: Store,
  api: Api,
  account: String,
  images: List(types.Image),
) -> Nil {
  let Snapshot(cached) = snapshot(store, account)
  let missing =
    images
    |> list.fold(dict.new(), fn(seen, image) {
      dict.insert(seen, types.image_identity(image), image)
    })
    |> dict.to_list
    |> list.filter(fn(item) { !dict.has_key(cached, item.0) })
  use <- bool.guard(when: missing == [], return: Nil)
  let _locked =
    albedo_file.with_lock(
      albedo_file.join(store.home, store.name <> "-files.upload"),
      albedo_file.Within(50),
      fn() { ensure_admitted(store, api, account, missing) },
    )
  Nil
}

fn ensure_admitted(
  store: Store,
  api: Api,
  account: String,
  missing: List(#(String, types.Image)),
) -> Result(Nil, Nil) {
  use prepared <- result.try(
    albedo_file.with_lock(cache_path(store), albedo_file.Forever, fn() {
      use cache <- result.try(load(store))
      use entries <- result.try(account_entries(cache, account))
      let entries = dict.filter(entries, fn(_, entry) { !expired(entry) })
      Ok(#(
        generation(store, account),
        list.filter(missing, fn(item) { !dict.has_key(entries, item.0) }),
      ))
    }),
  )
  use #(ticket, missing) <- result.try(prepared)
  let uploaded =
    parallel.map_carrying(missing, 4, network_context.carried, fn(item) {
      use entry <- result.try(upload_image(api, item.1))
      Ok(#(item.0, entry))
    })
    |> list.filter_map(fn(value) { value })
  use <- bool.guard(when: uploaded == [], return: Ok(Nil))
  use saved <- result.try(
    albedo_file.with_lock(cache_path(store), albedo_file.Forever, fn() {
      merge_uploaded(store, account, ticket, uploaded)
    }),
  )
  saved
}

fn merge_uploaded(
  store: Store,
  account: String,
  ticket: Generation,
  uploaded: List(#(String, Entry)),
) -> Result(Nil, Nil) {
  use <- bool.guard(when: generation(store, account) != ticket, return: Ok(Nil))
  use cache <- result.try(load(store))
  use entries <- result.try(account_entries(cache, account))
  let entries = dict.filter(entries, fn(_, entry) { !expired(entry) })
  let entries =
    list.fold(uploaded, entries, fn(acc, item) {
      dict.insert(acc, item.0, item.1)
    })
  save_account(store, cache, account, entries)
}

/// Capture fresh handles once per encoding. Invalid or quarantined caches
/// yield an empty snapshot and therefore inline image fallback.
pub fn snapshot(store: Store, account: String) -> Snapshot {
  let entries = case quarantined(store, account) {
    True -> Error(Nil)
    False -> {
      use cache <- result.try(load(store))
      account_entries(cache, account)
    }
  }
  Snapshot(
    entries
    |> result.unwrap(dict.new())
    |> dict.filter(fn(_, entry) { !expired(entry) }),
  )
}

/// The `source` of an image block for `data` by file id: a held picture's
/// own file, or the snapshot's upload of the payload. No disk I/O.
pub fn source(
  snapshot: Snapshot,
  data: types.ImageData,
) -> Result(json.Json, Nil) {
  use id <- result.try(case data {
    types.HeldData(file) -> Ok(file)
    types.InlineData(_) | types.StoredData(..) ->
      dict.get(snapshot.entries, identity(data))
      |> result.map(fn(entry) { entry.id })
  })
  Ok(
    json.object([
      #("type", json.string("file")),
      #("file_id", json.string(id)),
    ]),
  )
}

/// Quarantine this caller and fence in-flight uploads before purging handles.
/// Advancing the generation even on a failed purge prevents stale publication.
pub fn reject(store: Store, account: String, body: String) -> Nil {
  use <- bool.guard(
    when: !string.contains(body, "file_id") && !string.contains(body, "file_0"),
    return: Nil,
  )
  quarantine(store, account)
  let _purged =
    albedo_protect.attempt(fn() {
      albedo_file.with_lock(cache_path(store), albedo_file.Forever, fn() {
        let _generation = invalidate(store, account)
        use cache <- result.try(load(store))
        save_account(store, cache, account, dict.new())
      })
    })
  Nil
}

/// Called under the cache file mutex. A fresh generation fences old upload
/// tickets, and so does a lost one, because it is never recreated.
fn generation(store: Store, account: String) -> Generation {
  case memo.get(generations(), generation_key(store, account)) {
    Ok(generation) -> generation
    Error(Nil) -> invalidate(store, account)
  }
}

fn invalidate(store: Store, account: String) -> Generation {
  let generation = ids.unique_int()
  memo.put_for(
    generations(),
    generation_key(store, account),
    generation,
    for: daemon_lifetime_ms,
  )
  generation
}

fn identity(data: types.ImageData) -> String {
  case data {
    types.InlineData(base64) -> digest.sha256(<<base64:utf8>>) |> digest.hex
    types.StoredData(hash, ..) -> hash
    types.HeldData(file) -> file
  }
}

fn upload_image(api: Api, image: types.Image) -> Result(Entry, String) {
  use payload <- result.try(
    case types.image_data(image) {
      types.InlineData(data) -> Ok(data)
      types.StoredData(read: read, ..) -> read()
      types.HeldData(_) -> Error(Nil)
    }
    |> result.replace_error("image unavailable"),
  )
  use bytes <- result.try(
    bit_array.base64_decode(payload)
    |> result.replace_error("image unavailable"),
  )
  let mime = types.image_meta(image).0
  let filename = case mime {
    "image/jpeg" -> "image.jpg"
    "image/webp" -> "image.webp"
    _ -> "image.png"
  }
  upload_entry(api, filename, mime, bytes)
  |> result.map_error(fn(failure) { failure.detail })
}

/// Stores `bytes` as a file named `filename` of type `mime`, answering
/// Anthropic's file id.
pub fn upload(
  api: Api,
  filename: String,
  mime: String,
  bytes: BitArray,
) -> Result(String, Failure) {
  upload_entry(api, filename, mime, bytes)
  |> result.map(fn(entry) { entry.id })
}

fn upload_entry(
  api: Api,
  filename: String,
  mime: String,
  bytes: BitArray,
) -> Result(Entry, Failure) {
  let boundary = "albedo-" <> int.to_string(ids.unique_int())
  let body =
    bit_array.concat([
      <<
        {
          "--"
          <> boundary
          <> "\r\ncontent-disposition: form-data; name=\"file\"; filename=\""
          <> quoted(filename)
          <> "\"\r\ncontent-type: "
          <> mime
          <> "\r\n\r\n"
        }:utf8,
      >>,
      bytes,
      <<{ "\r\n--" <> boundary <> "--\r\n" }:utf8>>,
    ])
  use response <- result.try(
    http.request(
      "POST",
      api.url,
      headers(api),
      Some(buffered.Body("multipart/form-data; boundary=" <> boundary, body)),
      buffered.Timeouts(30_000, 10_000),
    )
    |> result.map_error(Failure(None, _)),
  )
  case response.status {
    200 ->
      metadata(response.body, bit_array.byte_size(bytes))
      |> result.map_error(Failure(None, _))
    status ->
      Error(Failure(
        Some(status),
        http.failure("Anthropic file upload", status, response.body),
      ))
  }
}

/// Deletes the file `id`. A file Anthropic no longer has counts as deleted.
pub fn delete(api: Api, id: String) -> Result(Nil, Failure) {
  use response <- result.try(
    http.request(
      "DELETE",
      api.url <> "/" <> id,
      headers(api),
      None,
      buffered.Timeouts(30_000, 10_000),
    )
    |> result.map_error(Failure(None, _)),
  )
  case response.status {
    200 | 204 | 404 -> Ok(Nil)
    status ->
      Error(Failure(
        Some(status),
        http.failure("Anthropic file delete", status, response.body),
      ))
  }
}

fn headers(api: Api) -> List(#(String, String)) {
  list.append(api.auth, [
    #("anthropic-version", "2023-06-01"),
    #("anthropic-beta", "files-api-2025-04-14"),
    #("accept", "application/json"),
  ])
}

/// A multipart filename with the characters that would end its quoted
/// string or header replaced.
fn quoted(filename: String) -> String {
  filename
  |> string.replace("\"", "_")
  |> string.replace("\\", "_")
  |> string.replace("\r", "_")
  |> string.replace("\n", "_")
}

fn metadata(bytes: BitArray, size: Int) -> Result(Entry, String) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use expires <- decode.optional_field(
      "expires_at",
      None,
      decode.optional(decode.dynamic),
    )
    let expires =
      option.then(expires, fn(value) {
        decode.run(value, decode.string) |> option.from_result
      })
    decode.success(Entry(
      id,
      size,
      option.map(expires, fn(stamp) {
        albedo_clock.parse_rfc3339(stamp) |> result.unwrap(0)
      }),
    ))
  }
  use entry <- result.try(
    json.parse_bits(bytes, decoder)
    |> result.replace_error("Anthropic file upload returned invalid metadata"),
  )
  case entry.id == "" {
    True -> Error("Anthropic file upload returned invalid metadata")
    False -> Ok(entry)
  }
}

fn expired(entry: Entry) -> Bool {
  case entry.expires_at {
    Some(at) -> at != 0 && at <= albedo_clock.system_ms()
    None -> False
  }
}

fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use bytes <- decode.optional_field("bytes", 0, decode.int)
  use expires <- decode.optional_field(
    "expires_at",
    None,
    decode.optional(decode.int),
  )
  decode.success(Entry(id, bytes, expires))
}

fn load(store: Store) -> Result(Cache, Nil) {
  use bytes <- result.try(albedo_file.read_optional(cache_path(store)))
  case bytes {
    None -> Ok(dict.new())
    Some(bytes) ->
      json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error(Nil)
  }
}

fn account_entries(
  cache: Cache,
  account: String,
) -> Result(Dict(String, Entry), Nil) {
  case dict.get(cache, account) {
    Error(_) -> Ok(dict.new())
    Ok(saved) ->
      decode.run(saved, decode.dict(decode.string, entry_decoder()))
      |> result.replace_error(Nil)
  }
}

fn save_account(
  store: Store,
  cache: Cache,
  account: String,
  entries: Dict(String, Entry),
) -> Result(Nil, Nil) {
  let saved =
    cache
    |> dict.delete(account)
    |> dict.to_list
    |> list.map(fn(item) { #(item.0, types.encode_value(item.1)) })
  let encoded =
    json.dict(entries, fn(key) { key }, fn(entry) {
      let fields = [
        #("id", json.string(entry.id)),
        #("bytes", json.int(entry.bytes)),
      ]
      json.object(case entry.expires_at {
        None -> fields
        Some(at) -> [#("expires_at", json.int(at)), ..fields]
      })
    })
  json.object([#(account, encoded), ..saved])
  |> json.to_string
  |> bit_array.from_string
  |> albedo_file.write_private(cache_path(store), _)
  |> result.replace_error(Nil)
}

/// The caller-local quarantine flag for one account's cache.
type Quarantine {
  AnthropicFilesQuarantine(home: String, name: String, account: String)
}

fn quarantined(store: Store, account: String) -> Bool {
  flag.is_set(AnthropicFilesQuarantine(store.home, store.name, account))
}

fn quarantine(store: Store, account: String) -> Nil {
  flag.set(AnthropicFilesQuarantine(store.home, store.name, account))
}
