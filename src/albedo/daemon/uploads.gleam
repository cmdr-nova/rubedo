//// Files attached to chat inputs. Save bytes beside pasted text, under the
//// same retention policy, and add their paths to the model's message only.

import albedo/daemon/note
import albedo/harness/location
import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub const max_files = 10

pub const max_bytes = 20_971_520

pub type Upload {
  Upload(name: String, data: String)
}

/// The message to scan for prose features. Backed filename labels are metadata,
/// so a file called `$demo.txt` must not activate the `demo` skill.
pub fn prose(text: String, files: List(Upload)) -> String {
  files
  |> list.index_map(fn(file, index) {
    let number = int.to_string(index + 1)
    let name = file.name |> string.replace("[", "_") |> string.replace("]", "_")
    #("[File #" <> number <> ": " <> name <> "]", "[File #" <> number <> "]")
  })
  |> list.fold(text, fn(text, marker) {
    string.replace(text, marker.0, marker.1)
  })
}

/// Validate every file before writing any. Content-addressed names make a
/// conflicting concurrent admission unable to overwrite an accepted input.
pub fn expand(
  text: String,
  files: List(Upload),
  home: String,
  session: String,
  input: String,
  workspace: location.Location,
) -> Result(String, String) {
  use _ <- result.try(case workspace {
    location.Local(_) -> Ok(Nil)
    location.Remote(..) -> Error("file attachments require a local workspace")
  })
  use decoded <- result.try(
    list.try_map(files, fn(file) {
      use bytes <- result.try(
        bit_array.base64_decode(file.data)
        |> result.replace_error("attached file is not valid base64"),
      )
      case valid_name(file.name) {
        True -> Ok(#(file.name, bytes))
        False -> Error("attached file must have a plain filename")
      }
    }),
  )
  let total =
    list.fold(decoded, 0, fn(total, file) {
      total + bit_array.byte_size(file.1)
    })
  use _ <- result.try(case total <= max_bytes {
    True -> Ok(Nil)
    False -> Error("attached files exceed 20 MiB")
  })
  use paths <- result.try(
    list.try_map(decoded, fn(file) {
      let #(name, bytes) = file
      let hash = crypto.hash(crypto.Sha256, bytes) |> bit_array.base16_encode
      let path =
        string.join(
          [home, "pastes", session, input <> "-" <> hash <> extension(name)],
          "/",
        )
      use _ <- result.map(write(path, bytes))
      "Attached file " <> quoted(name) <> ": " <> quoted(path)
    }),
  )
  case paths {
    [] -> Ok(text)
    _ ->
      // Session titles and previews use the person's prose, not storage paths.
      Ok(
        text
        <> "\n\n"
        <> note.wrap("attachments", "\n" <> string.join(paths, "\n") <> "\n"),
      )
  }
}

// A filename can contain '<system-note'; keep it JSON data inside our note.
fn quoted(text: String) -> String {
  json.to_string(json.string(text)) |> string.replace("<", "\\u003c")
}

fn extension(name: String) -> String {
  let suffix = string.split(name, ".") |> list.last |> result.unwrap("")
  case
    string.contains(name, ".")
    && string.byte_size(suffix) <= 16
    && suffix != ""
    && list.all(string.to_graphemes(suffix), string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
      _,
    ))
  {
    True -> "." <> suffix
    False -> ""
  }
}

fn valid_name(name: String) -> Bool {
  name != ""
  && name != "."
  && name != ".."
  && string.byte_size(name) <= 255
  && !list.any(["/", "\\", "\u{0}", "\n", "\r"], string.contains(name, _))
}

@external(erlang, "albedo_pastes", "write")
fn write(path: String, bytes: BitArray) -> Result(Nil, String)
