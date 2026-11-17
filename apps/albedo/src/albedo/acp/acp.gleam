//// Values an ACP editor connection supplies: its attachment token, its
//// prompt blocks, and its MCP servers. Decoding belongs to http_api;
//// this module owns their validation, durable identity, and the text the
//// model reads. See robot-docs/acp.md.

import albedo_sdk/editor_mcp
import gleam/bit_array
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type McpServer =
  editor_mcp.McpServer

/// A durable overlay server identity without literal secret values.
pub type Identity {
  Identity(name: String, fingerprint: String)
}

pub type Block {
  TextBlock(text: String, annotations: Option(Dynamic), meta: Option(Dynamic))
  ResourceLink(
    uri: String,
    name: String,
    title: Option(String),
    description: Option(String),
    mime_type: Option(String),
    size: Option(Int),
    path: Option(String),
    annotations: Option(Dynamic),
    meta: Option(Dynamic),
  )
}

/// The token's SHA-256 digest; the daemon never keeps the token itself.
pub type Digest {
  Digest(BitArray)
}

/// A canonical attachment token: 32 bytes as unpadded base64url.
pub fn digest(token: String) -> Result(Digest, Nil) {
  use bytes <- result.try(bit_array.base64_url_decode(token))
  case
    bit_array.byte_size(bytes) == 32
    && bit_array.base64_url_encode(bytes, False) == token
  {
    True -> Ok(Digest(sha256(bit_array.from_string(token))))
    False -> Error(Nil)
  }
}

/// Constant-time comparison of two digests.
pub fn same(left: Digest, right: Digest) -> Bool {
  let Digest(left) = left
  let Digest(right) = right
  secure_compare(left, right)
}

fn sha256(data: BitArray) -> BitArray {
  crypto.hash(crypto.Sha256, data)
}

fn secure_compare(left: BitArray, right: BitArray) -> Bool {
  crypto.secure_compare(left, right)
}

fn hmac(key: BitArray, data: BitArray) -> BitArray {
  crypto.hmac(data, crypto.Sha256, key)
}

/// 32 random bytes, created once with mode 0600 and never rotated: creation
/// receipts outlive daemon restarts, and their fingerprints must still match.
fn fingerprint_key(home: String) -> Result(BitArray, String) {
  let path = join_path(home, "acp-fingerprint.key")
  case read_file(path) {
    Ok(key) ->
      case bit_array.byte_size(key) == 32 {
        True -> Ok(key)
        False -> Error("ACP fingerprint key is malformed")
      }
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("enoent")) {
        True -> create_key(path)
        False -> Error("ACP fingerprint key is unreadable")
      }
  }
}

/// Write a fresh key beside `path`, then hard-link it into place. The link
/// fails when another process created the key first. The first key then wins
/// and this one is discarded.
fn create_key(path: String) -> Result(BitArray, String) {
  let key = crypto.strong_random_bytes(32)
  let temporary = path <> ".tmp." <> int.to_string(unique_integer([Positive]))
  let written = case open_file(temporary, [Write, Raw, Binary, Exclusive]) {
    Ok(device) -> {
      let assert True = change_mode(temporary, 0o600) == file_ok()
      let written = write_file(device, key)
      let _ = sync_file(device)
      let assert True = close_file(device) == file_ok()
      written == file_ok()
    }
    Error(_) -> False
  }
  let outcome = case written {
    False -> Error("ACP fingerprint key cannot be created")
    True -> {
      let linked = make_link(temporary, path)
      let exists = #(atom.create("error"), atom.create("eexist"))
      case linked == file_ok(), linked == to_dynamic(exists) {
        True, _ -> Ok(key)
        False, True -> existing_key(path)
        False, False -> Error("ACP fingerprint key cannot be created")
      }
    }
  }
  let _ = delete_file(temporary)
  outcome
}

fn existing_key(path: String) -> Result(BitArray, String) {
  case read_file(path) {
    Ok(key) ->
      case bit_array.byte_size(key) == 32 {
        True -> Ok(key)
        False -> Error("ACP fingerprint key is unreadable")
      }
    Error(_) -> Error("ACP fingerprint key is unreadable")
  }
}

fn file_ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

type Device

/// `file:open` modes and the `unique_integer` option, as Erlang atoms.
type FileOption {
  Write
  Raw
  Binary
  Exclusive
  Positive
}

@external(erlang, "filename", "join")
fn join_path(directory: String, name: String) -> String

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(FileOption)) -> Result(Device, Dynamic)

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write")
fn write_file(device: Device, bytes: BitArray) -> Dynamic

@external(erlang, "file", "sync")
fn sync_file(device: Device) -> Dynamic

@external(erlang, "file", "close")
fn close_file(device: Device) -> Dynamic

@external(erlang, "file", "make_link")
fn make_link(existing: String, new: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(FileOption)) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

/// Why a server list cannot be an overlay; `Conflict` is a 409.
pub type Rejection {
  Invalid(String)
  Conflict(String)
}

/// Reject duplicate editor names before dropping servers supplied by daemon settings.
pub fn resolve_servers(
  servers: List(McpServer),
  configured: List(String),
) -> Result(List(McpServer), Rejection) {
  use _ <- result.try(
    case unique(list.map(servers, fn(server) { server.name })) {
      True -> Ok(Nil)
      False -> Error(Conflict("two MCP servers share a name"))
    },
  )
  let servers =
    list.filter(servers, fn(server) { !list.contains(configured, server.name) })
  use _ <- result.try(list.try_each(servers, validate_server))
  Ok(servers)
}

fn validate_server(server: McpServer) -> Result(Nil, Rejection) {
  case server {
    editor_mcp.HttpServer(name, _, headers) ->
      case
        unique(list.map(headers, fn(header) { string.lowercase(header.name) }))
      {
        True -> Ok(Nil)
        False ->
          Error(Invalid("MCP server " <> name <> " repeats an HTTP header"))
      }
    editor_mcp.McpServer(name, command, _, env) -> {
      use _ <- result.try(case string.starts_with(command, "/") {
        True -> Ok(Nil)
        False ->
          Error(Invalid(
            "MCP server " <> name <> " needs an absolute command path",
          ))
      })
      case unique(list.map(env, fn(variable) { variable.name })) {
        True -> Ok(Nil)
        False ->
          Error(Invalid(
            "MCP server " <> name <> " repeats an environment variable",
          ))
      }
    }
  }
}

fn unique(names: List(String)) -> Bool {
  list.length(list.unique(names)) == list.length(names)
}

/// Each server's name and keyed fingerprint, in the order supplied.
pub fn identities(
  home: String,
  servers: List(McpServer),
) -> Result(List(Identity), String) {
  use key <- result.try(fingerprint_key(home))
  Ok(
    list.map(servers, fn(server) {
      Identity(
        server.name,
        hmac(key, bit_array.from_string(canonical(server)))
          |> bit_array.base64_url_encode(False),
      )
    }),
  )
}

/// Keep the stdio encoding stable for existing durable receipts.
fn canonical(server: McpServer) -> String {
  case server {
    editor_mcp.McpServer(_, command, args, env) ->
      json.object([
        #("command", json.string(command)),
        #("args", json.array(args, json.string)),
        #(
          "env",
          canonical_pairs(list.map(env, fn(pair) { #(pair.name, pair.value) })),
        ),
      ])
    editor_mcp.HttpServer(_, url, headers) ->
      json.object([
        #("type", json.string("http")),
        #("url", json.string(url)),
        #(
          "headers",
          canonical_pairs(
            list.map(headers, fn(pair) {
              #(string.lowercase(pair.name), pair.value)
            }),
          ),
        ),
      ])
  }
  |> json.to_string
}

fn canonical_pairs(pairs: List(#(String, String))) -> json.Json {
  pairs
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> json.array(fn(pair) {
    json.preprocessed_array([json.string(pair.0), json.string(pair.1)])
  })
}

/// Overlays are identical when they hold the same servers by name, whatever
/// the order of servers, environment variables, or headers.
pub fn same_overlay(left: List(McpServer), right: List(McpServer)) -> Bool {
  let keyed = fn(servers: List(McpServer)) {
    list.map(servers, fn(server) { #(server.name, canonical(server)) })
    |> dict.from_list
  }
  list.length(left) == list.length(right) && keyed(left) == keyed(right)
}

pub fn encode_identities(identities: List(Identity)) -> json.Json {
  json.array(identities, fn(identity) {
    json.object([
      #("name", json.string(identity.name)),
      #("fingerprint", json.string(identity.fingerprint)),
    ])
  })
}

/// Decode the absolute path of a `file:` URI. Other schemes return None.
/// The URI must have an empty or `localhost` authority and no query or fragment.
/// Decode the path once, leaving `+` unchanged.
pub fn file_path(uri: String) -> Result(Option(String), String) {
  case string.split_once(uri, ":") {
    Error(_) -> Error("resource link URI has no scheme")
    Ok(#(scheme, rest)) ->
      case valid_scheme(scheme), string.lowercase(scheme) {
        False, _ -> Error("resource link URI has an invalid scheme")
        True, "file" -> local_path(rest) |> result.map(Some)
        True, _ -> Ok(None)
      }
  }
}

fn valid_scheme(scheme: String) -> Bool {
  case string.to_graphemes(scheme) {
    [first, ..rest] ->
      letter(first)
      && list.all(rest, fn(char) {
        letter(char) || digit(char) || char == "+" || char == "-" || char == "."
      })
    [] -> False
  }
}

fn letter(char: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ", char)
}

fn digit(char: String) -> Bool {
  string.contains("0123456789", char)
}

fn local_path(rest: String) -> Result(String, String) {
  use _ <- result.try(
    case string.contains(rest, "?") || string.contains(rest, "#") {
      True -> Error("file URI must not carry a query or fragment")
      False -> Ok(Nil)
    },
  )
  use encoded <- result.try(case rest {
    "//" <> authority_and_path ->
      case string.split_once(authority_and_path, "/") {
        Ok(#(authority, path)) ->
          case string.lowercase(authority) {
            "" | "localhost" -> Ok("/" <> path)
            _ -> Error("file URI must name a local path")
          }
        Error(_) -> Error("file URI has no path")
      }
    "/" <> _ -> Ok(rest)
    _ -> Error("file URI must be absolute")
  })
  use decoded <- result.try(
    percent_decode(encoded) |> result.replace_error("file URI has a bad escape"),
  )
  case string.starts_with(decoded, "/"), string.contains(decoded, "\u{0}") {
    True, False -> Ok(decoded)
    _, _ -> Error("file URI must decode to an absolute path")
  }
}

/// RFC 3986 path decoding, once: `+` is literal and a malformed escape fails,
/// as does a result that is not UTF-8.
fn percent_decode(path: String) -> Result(String, Nil) {
  use bytes <- result.try(unescape(<<path:utf8>>, <<>>))
  bit_array.to_string(bytes)
}

fn unescape(rest: BitArray, decoded: BitArray) -> Result(BitArray, Nil) {
  case rest {
    <<"%":utf8, high, low, rest:bytes>> -> {
      use digits <- result.try(bit_array.to_string(<<high, low>>))
      use byte <- result.try(int.base_parse(digits, 16))
      unescape(rest, <<decoded:bits, byte:8>>)
    }
    <<"%":utf8, _:bytes>> -> Error(Nil)
    <<byte, rest:bytes>> -> unescape(rest, <<decoded:bits, byte>>)
    _ -> Ok(decoded)
  }
}

/// What the model reads: text verbatim, each resource link as a reference.
/// Nothing is fetched; tools read files from disk when the model wants them.
pub fn render(blocks: List(Block)) -> String {
  list.map(blocks, fn(block) {
    case block {
      TextBlock(text:, ..) -> text
      ResourceLink(
        uri:,
        name:,
        path:,
        title:,
        description:,
        mime_type:,
        size:,
        ..,
      ) -> {
        let location = case path {
          Some(path) -> "file " <> path <> " (" <> uri <> ")"
          None -> uri
        }
        let details =
          [
            option.map(title, fn(title) { "title: " <> title }),
            option.map(description, fn(description) {
              "description: " <> description
            }),
            option.map(mime_type, fn(mime) { "type: " <> mime }),
            option.map(size, fn(bytes) { int.to_string(bytes) <> " bytes" }),
          ]
          |> option.values
        "[Resource "
        <> name
        <> ": "
        <> location
        <> case details {
          [] -> "]"
          _ -> "; " <> string.join(details, ", ") <> "]"
        }
      }
    }
  })
  |> string.join("\n")
}

/// The durable intent: every block in order with its metadata and URI.
pub fn encode_blocks(
  blocks: List(Block),
  encode_dynamic: fn(Dynamic) -> json.Json,
) -> json.Json {
  let optional = fn(key: String, value: Option(a), encode: fn(a) -> json.Json) {
    case value {
      Some(value) -> [#(key, encode(value))]
      None -> []
    }
  }
  json.array(blocks, fn(block) {
    case block {
      TextBlock(text, annotations, meta) ->
        json.object(
          list.flatten([
            [#("type", json.string("text")), #("text", json.string(text))],
            optional("annotations", annotations, encode_dynamic),
            optional("meta", meta, encode_dynamic),
          ]),
        )
      ResourceLink(
        uri,
        name,
        title,
        description,
        mime_type,
        size,
        path,
        annotations,
        meta,
      ) ->
        json.object(
          list.flatten([
            [
              #("type", json.string("resource_link")),
              #("uri", json.string(uri)),
              #("name", json.string(name)),
              #("path", json.nullable(path, json.string)),
            ],
            optional("title", title, json.string),
            optional("description", description, json.string),
            optional("mime_type", mime_type, json.string),
            optional("size", size, json.int),
            optional("annotations", annotations, encode_dynamic),
            optional("meta", meta, encode_dynamic),
          ]),
        )
    }
  })
}
