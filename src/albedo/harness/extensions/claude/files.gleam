//// Claude Files policy and persistent, account-scoped content cache.
//// Short file transactions capture and merge uploads; network work runs outside
//// them. Rejection generations fence stale completion.

import albedo/harness/sdk/http
import albedo/harness/sdk/network_context
import albedo/openai_api/types
import albedo_bytes/digest
import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_http/buffered
import albedo_process/flag
import albedo_process/memo
import albedo_process/parallel
import albedo_protect
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const cache_name = "claude-files.json"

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
  memo.new("albedo/harness/extensions/claude/files.generations", decode.int)
}

fn generation_key(home: String, account: String) -> String {
  json.array([home, account], json.string) |> json.to_string
}

/// Upload missing images without holding the cache mutation lock. A busy
/// home-wide upload slot falls back inline after 50 ms instead of queueing
/// behind network work. Each admitted batch has four linked workers.
pub fn ensure(
  home: String,
  auth: #(String, String),
  account: String,
  endpoint: String,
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
  case images == [] || quarantined(home, account) || auth.1 == "" {
    True -> Nil
    False -> {
      let _ =
        albedo_protect.attempt(fn() {
          let Snapshot(cached) = snapshot(home, account)
          let missing =
            images
            |> list.fold(dict.new(), fn(images, image) {
              dict.insert(images, types.image_identity(image), image)
            })
            |> dict.to_list
            |> list.filter(fn(item) { !dict.has_key(cached, item.0) })
          case missing {
            [] -> Nil
            _ -> {
              let _ =
                albedo_file.with_lock(
                  albedo_file.join(home, "claude-files.upload"),
                  albedo_file.Within(50),
                  fn() {
                    ensure_admitted(home, auth, account, endpoint, missing)
                  },
                )
              Nil
            }
          }
        })
      Nil
    }
  }
}

fn ensure_admitted(
  home: String,
  auth: #(String, String),
  account: String,
  endpoint: String,
  missing: List(#(String, types.Image)),
) -> Result(Nil, Nil) {
  use prepared <- result.try(
    albedo_file.with_lock(
      albedo_file.join(home, cache_name),
      albedo_file.Forever,
      fn() {
        use cache <- result.try(load(home))
        use entries <- result.try(account_entries(cache, account))
        let entries = dict.filter(entries, fn(_, entry) { !expired(entry) })
        Ok(#(
          generation(home, account),
          list.filter(missing, fn(item) { !dict.has_key(entries, item.0) }),
        ))
      },
    ),
  )
  use #(ticket, missing) <- result.try(prepared)
  let uploaded =
    parallel.map_carrying(missing, 4, network_context.carried, fn(item) {
      use entry <- result.try(upload(endpoint, auth, item.1))
      Ok(#(item.0, entry))
    })
    |> list.filter_map(fn(value) { value })
  case uploaded {
    [] -> Ok(Nil)
    _ -> {
      use saved <- result.try(
        albedo_file.with_lock(
          albedo_file.join(home, cache_name),
          albedo_file.Forever,
          fn() {
            case generation(home, account) == ticket {
              False -> Ok(Nil)
              True -> {
                use cache <- result.try(load(home))
                use entries <- result.try(account_entries(cache, account))
                let entries =
                  dict.filter(entries, fn(_, entry) { !expired(entry) })
                let entries =
                  list.fold(uploaded, entries, fn(entries, item) {
                    dict.insert(entries, item.0, item.1)
                  })
                save_account(home, cache, account, entries)
              }
            }
          },
        ),
      )
      saved
    }
  }
}

/// Capture fresh handles once per encoding. Invalid or quarantined caches
/// yield an empty snapshot and therefore inline image fallback.
pub fn snapshot(home: String, account: String) -> Snapshot {
  let entries = case quarantined(home, account) {
    True -> Error(Nil)
    False -> {
      use cache <- result.try(load(home))
      account_entries(cache, account)
    }
  }
  Snapshot(
    entries
    |> result.unwrap(dict.new())
    |> dict.filter(fn(_, entry) { !expired(entry) }),
  )
}

/// Project a file handle from the current request's snapshot without disk I/O.
pub fn source(
  snapshot: Snapshot,
  data: types.ImageData,
) -> Result(json.Json, Nil) {
  use entry <- result.try(dict.get(snapshot.entries, identity(data)))
  Ok(
    json.object([
      #("type", json.string("file")),
      #("file_id", json.string(entry.id)),
    ]),
  )
}

/// Quarantine this caller and fence in-flight uploads before purging handles.
/// Advancing the generation even on a failed purge prevents stale publication.
pub fn reject(home: String, account: String, body: String) -> Nil {
  case string.contains(body, "file_id") || string.contains(body, "file_0") {
    False -> Nil
    True -> {
      quarantine(home, account)
      let _ =
        albedo_protect.attempt(fn() {
          albedo_file.with_lock(
            albedo_file.join(home, cache_name),
            albedo_file.Forever,
            fn() {
              let _ = invalidate(home, account)
              use cache <- result.try(load(home))
              save_account(home, cache, account, dict.new())
            },
          )
        })
      Nil
    }
  }
}

/// Called under the cache file mutex. A fresh generation fences old upload
/// tickets, and so does a lost one, because it is never recreated.
fn generation(home: String, account: String) -> Generation {
  case memo.get(generations(), generation_key(home, account)) {
    Ok(generation) -> generation
    Error(Nil) -> invalidate(home, account)
  }
}

fn invalidate(home: String, account: String) -> Generation {
  let generation = ids.unique_int()
  memo.put_for(
    generations(),
    generation_key(home, account),
    generation,
    for: daemon_lifetime_ms,
  )
  generation
}

fn identity(data: types.ImageData) -> String {
  case data {
    types.InlineData(base64) -> digest.sha256(<<base64:utf8>>) |> digest.hex
    types.StoredData(hash, ..) -> hash
  }
}

fn upload(
  endpoint: String,
  auth: #(String, String),
  image: types.Image,
) -> Result(Entry, String) {
  use payload <- result.try(
    case types.image_data(image) {
      types.InlineData(data) -> Ok(data)
      types.StoredData(read: read, ..) -> read()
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
  let boundary = "albedo-" <> int.to_string(ids.unique_int())
  let body =
    bit_array.concat([
      <<
        {
          "--"
          <> boundary
          <> "\r\ncontent-disposition: form-data; name=\"file\"; filename=\""
          <> filename
          <> "\"\r\ncontent-type: "
          <> mime
          <> "\r\n\r\n"
        }:utf8,
      >>,
      bytes,
      <<{ "\r\n--" <> boundary <> "--\r\n" }:utf8>>,
    ])
  use response <- result.try(http.request(
    "POST",
    endpoint <> "/v1/files",
    [
      auth,
      #("anthropic-version", "2023-06-01"),
      #("anthropic-beta", "files-api-2025-04-14"),
      #("accept", "application/json"),
    ],
    Some(buffered.Body("multipart/form-data; boundary=" <> boundary, body)),
    buffered.Timeouts(30_000, 10_000),
  ))
  case response.status {
    200 -> metadata(response.body, bit_array.byte_size(bytes))
    status ->
      Error(http.failure("Anthropic file upload", status, response.body))
  }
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

fn load(home: String) -> Result(Cache, Nil) {
  use bytes <- result.try(
    albedo_file.read_optional(albedo_file.join(home, cache_name)),
  )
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
  home: String,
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
  |> albedo_file.write_private(albedo_file.join(home, cache_name), _)
  |> result.replace_error(Nil)
}

/// The caller-local quarantine flag for one account's cache.
type Quarantine {
  ClaudeFilesQuarantine(home: String, account: String)
}

fn quarantined(home: String, account: String) -> Bool {
  flag.is_set(ClaudeFilesQuarantine(home:, account:))
}

fn quarantine(home: String, account: String) -> Nil {
  flag.set(ClaudeFilesQuarantine(home:, account:))
}
