//// Claude Files policy and persistent, account-scoped content cache.
//// The file mutex covers the complete upload batch and rejection. No callback
//// under it acquires the settings lock; HTTP and worker lifetime stay in SDK.

import albedo/clock
import albedo/harness/sdk/concurrent
import albedo/harness/sdk/digest
import albedo/harness/sdk/file
import albedo/harness/sdk/http
import albedo/harness/sdk/ids
import albedo/harness/sdk/protect
import albedo/openai_api/types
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

/// Upload missing request images, retaining partial successes. Failure leaves
/// uncached images inline. Four linked workers run at once; caller termination
/// stops the batch and releases its home/file mutex without publishing it.
pub fn ensure(
  home: String,
  auth: #(String, String),
  account: String,
  endpoint: String,
  request: types.Request,
) -> Nil {
  let _ =
    protect.attempt(fn() {
      file.with_lock(home, cache_name, fn() {
        let _ = ensure_locked(home, auth, account, endpoint, request)
        Nil
      })
    })
  Nil
}

fn ensure_locked(
  home: String,
  auth: #(String, String),
  account: String,
  endpoint: String,
  request: types.Request,
) -> Result(Nil, Nil) {
  use cache <- result.try(load(home))
  use previous <- result.try(account_entries(cache, account))
  let current = dict.filter(previous, fn(_, entry) { !expired(entry) })
  let missing =
    request.input
    |> list.flat_map(fn(item) {
      case item {
        types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
        _ -> []
      }
    })
    |> list.fold(dict.new(), fn(images, image) {
      dict.insert(images, types.image_identity(image), image)
    })
    |> dict.to_list
    |> list.filter(fn(item) { !dict.has_key(current, item.0) })
  let uploaded = case quarantined(home, account) || auth.1 == "" {
    True -> []
    False ->
      concurrent.map(missing, 4, fn(item) {
        use entry <- result.try(upload(endpoint, auth, item.1))
        Ok(#(item.0, entry))
      })
  }
  let next =
    list.fold(uploaded, current, fn(entries, uploaded) {
      case uploaded {
        Ok(#(key, entry)) -> dict.insert(entries, key, entry)
        Error(_) -> entries
      }
    })
  case next == previous {
    True -> Ok(Nil)
    False -> save_account(home, cache, account, next)
  }
}

/// Read a fresh persistent handle for wire projection. Expired, unavailable,
/// or caller-quarantined entries fall back to the image's inline representation.
pub fn file_source(
  home: String,
  account: String,
  data: types.ImageData,
) -> Result(json.Json, Nil) {
  case quarantined(home, account) {
    True -> Error(Nil)
    False -> {
      use cache <- result.try(load(home))
      use entries <- result.try(account_entries(cache, account))
      use entry <- result.try(dict.get(entries, identity(data)))
      case expired(entry) {
        True -> Error(Nil)
        False ->
          Ok(
            json.object([
              #("type", json.string("file")),
              #("file_id", json.string(entry.id)),
            ]),
          )
      }
    }
  }
}

/// Quarantine this caller's account after a file-related provider rejection and
/// purge shared handles under the upload mutex. An earlier batch must finish
/// before this purge, so its stale completion cannot resurrect rejected IDs.
pub fn reject(home: String, account: String, body: String) -> Nil {
  case string.contains(body, "file_id") || string.contains(body, "file_0") {
    False -> Nil
    True -> {
      quarantine(home, account)
      let _ =
        protect.attempt(fn() {
          file.with_lock(home, cache_name, fn() {
            use cache <- result.try(load(home))
            save_account(home, cache, account, dict.new())
          })
        })
      Nil
    }
  }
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
    Some(http.Body("multipart/form-data; boundary=" <> boundary, body)),
    http.Timeouts(30_000, 10_000),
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
        clock.parse_rfc3339(stamp) |> result.unwrap(0)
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
    Some(at) -> at != 0 && at <= clock.system_ms()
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
  use bytes <- result.try(file.home_read_optional(home, cache_name))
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
  |> file.home_write(home, cache_name, _)
}

@external(erlang, "albedo_claude_files", "quarantined")
fn quarantined(home: String, account: String) -> Bool

@external(erlang, "albedo_claude_files", "quarantine")
fn quarantine(home: String, account: String) -> Nil
