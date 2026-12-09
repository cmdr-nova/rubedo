//// Serving an artifact's files: their content types, and the bridge every
//// HTML file gets first thing in its head (extensions/artifacts/README.md).

import albedo_ext_artifacts/ledger
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// A version's entry address, or the address that follows the latest version.
pub fn address(
  artifact: ledger.Artifact,
  version: Option(ledger.Version),
) -> String {
  let root = "/frame/" <> artifact.id <> "." <> artifact.key <> "/"
  case version {
    None -> root <> "latest/"
    Some(version) ->
      root
      <> int.to_string(version.version)
      <> "/"
      <> encoded_path(version.entry)
  }
}

/// Escape a manifest path for an address, preserving its folder separators.
pub fn encoded_path(path: String) -> String {
  path
  |> string.split("/")
  |> list.map(uri.percent_encode)
  |> string.join("/")
}

/// The content type a browser needs for a file, from its extension.
pub fn content_type(path: String) -> String {
  let extension =
    path
    |> string.split("/")
    |> list.last
    |> result.unwrap("")
    |> string.split(".")
    |> list.last
    |> result.unwrap("")
    |> string.lowercase
  case extension {
    "html" | "htm" -> "text/html; charset=utf-8"
    "js" | "mjs" | "cjs" -> "text/javascript; charset=utf-8"
    "css" -> "text/css; charset=utf-8"
    "json" | "map" -> "application/json; charset=utf-8"
    "webmanifest" -> "application/manifest+json; charset=utf-8"
    "txt" -> "text/plain; charset=utf-8"
    "md" -> "text/markdown; charset=utf-8"
    "csv" -> "text/csv; charset=utf-8"
    "xml" -> "application/xml; charset=utf-8"
    "svg" -> "image/svg+xml"
    "png" -> "image/png"
    "jpg" | "jpeg" -> "image/jpeg"
    "gif" -> "image/gif"
    "webp" -> "image/webp"
    "avif" -> "image/avif"
    "ico" -> "image/x-icon"
    "wasm" -> "application/wasm"
    "woff" -> "font/woff"
    "woff2" -> "font/woff2"
    "ttf" -> "font/ttf"
    "otf" -> "font/otf"
    "mp3" -> "audio/mpeg"
    "wav" -> "audio/wav"
    "ogg" | "oga" -> "audio/ogg"
    "m4a" -> "audio/mp4"
    "mp4" | "m4v" -> "video/mp4"
    "webm" -> "video/webm"
    "glb" -> "model/gltf-binary"
    "gltf" -> "model/gltf+json"
    "pdf" -> "application/pdf"
    _ -> "application/octet-stream"
  }
}

pub fn is_html(path: String) -> Bool {
  string.starts_with(content_type(path), "text/html")
}

/// The file a request path names: itself, or the `index.html` of a folder.
pub fn resolve(
  files: List(ledger.File),
  path: String,
) -> Result(ledger.File, Nil) {
  let wanted = case path == "" || string.ends_with(path, "/") {
    True -> path <> "index.html"
    False -> path
  }
  list.find(files, fn(file) { file.path == wanted })
}

/// `html` with the bridge in front of everything else in its head, so its
/// storage stands in before the page's own scripts run.
pub fn inject(
  html: BitArray,
  bridge: String,
  artifact: ledger.Artifact,
  version: Int,
  follow: Bool,
  state: String,
) -> BitArray {
  let boot =
    json.object([
      #("id", json.string(artifact.id)),
      #("version", json.int(version)),
      #("latest", json.int(artifact.version)),
      // Served from `latest/`, so a tab of its own reloads when it moves.
      #("follow", json.bool(follow)),
      #("title", json.string(artifact.title)),
      #(
        "base",
        json.string(
          "/frame/"
          <> artifact.id
          <> "."
          <> artifact.key
          <> "/"
          <> json.to_string(json.int(version))
          <> "/",
        ),
      ),
      #("state", json.string(state)),
    ])
    |> json.to_string
    // Inside a script element only `</script` and `<!--` end or confuse it.
    |> string.replace("<", "\\u003c")
  let script =
    "<script>window.__albedo=" <> boot <> ";\n" <> bridge <> "\n</script>"
  let at = case head_end(html, 0) {
    Ok(at) -> at
    // No head: after the doctype if there is one, so the page keeps
    // standards mode.
    Error(_) ->
      case doctype_end(html) {
        Ok(at) -> at
        Error(_) -> 0
      }
  }
  case
    bit_array.slice(html, 0, at),
    bit_array.slice(html, at, bit_array.byte_size(html) - at)
  {
    Ok(before), Ok(after) -> bit_array.concat([before, <<script:utf8>>, after])
    _, _ -> bit_array.concat([<<script:utf8>>, html])
  }
}

// Byte offsets after `<head ...>`, found byte by byte in ASCII, so a page in
// any encoding keeps its bytes.
fn head_end(html: BitArray, at: Int) -> Result(Int, Nil) {
  case html {
    <<60, byte_h, byte_e, byte_a, byte_d, next, rest:bytes>> ->
      case is_head_tag(byte_h, byte_e, byte_a, byte_d, next) {
        True -> head_close(next, rest, at + 6)
        False ->
          head_end(<<byte_h, byte_e, byte_a, byte_d, next, rest:bits>>, at + 1)
      }
    <<_, rest:bytes>> -> head_end(rest, at + 1)
    _ -> Error(Nil)
  }
}

fn is_head_tag(
  byte_h: Int,
  byte_e: Int,
  byte_a: Int,
  byte_d: Int,
  next: Int,
) -> Bool {
  lower(byte_h) == 104
  && lower(byte_e) == 101
  && lower(byte_a) == 97
  && lower(byte_d) == 100
  && is_tag_delimiter(next)
}

fn is_tag_delimiter(byte: Int) -> Bool {
  byte == 62 || byte == 32 || byte == 9 || byte == 10 || byte == 13
}

fn head_close(next: Int, rest: BitArray, after_tag: Int) -> Result(Int, Nil) {
  case next {
    62 -> Ok(after_tag)
    _ -> close(rest, after_tag, 0)
  }
}

// A closing bracket inside a quoted attribute is part of its value.
fn close(html: BitArray, at: Int, quote: Int) -> Result(Int, Nil) {
  case html, quote {
    <<62, _:bytes>>, 0 -> Ok(at + 1)
    <<byte, rest:bytes>>, 0 if byte == 34 || byte == 39 ->
      close(rest, at + 1, byte)
    <<byte, rest:bytes>>, quote if byte == quote -> close(rest, at + 1, 0)
    <<_, rest:bytes>>, _ -> close(rest, at + 1, quote)
    _, _ -> Error(Nil)
  }
}

fn doctype_end(html: BitArray) -> Result(Int, Nil) {
  let skipped = skip_space(html, 0)
  use rest <- result.try(bit_array.slice(
    html,
    skipped,
    bit_array.byte_size(html) - skipped,
  ))
  case rest {
    <<60, 33, d, o, c, t, y, p, e, tail:bytes>> ->
      case
        lower(d) == 100
        && lower(o) == 111
        && lower(c) == 99
        && lower(t) == 116
        && lower(y) == 121
        && lower(p) == 112
        && lower(e) == 101
      {
        True -> close(tail, skipped + 9, 0)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn skip_space(html: BitArray, at: Int) -> Int {
  case html {
    <<byte, rest:bytes>>
      if byte == 32 || byte == 9 || byte == 10 || byte == 13
    -> skip_space(rest, at + 1)
    // A UTF-8 byte order mark.
    <<239, 187, 191, rest:bytes>> if at == 0 -> skip_space(rest, 3)
    _ -> at
  }
}

fn lower(byte: Int) -> Int {
  use <- bool.guard(when: byte >= 65 && byte <= 90, return: byte + 32)
  byte
}
