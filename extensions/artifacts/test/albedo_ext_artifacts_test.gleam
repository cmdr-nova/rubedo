//// An artifact's frame address and the bridge script it serves. The
//// defects: an entry path whose reserved characters, spaces or non-ASCII
//// text break the address or decode to another file, folder separators
//// escaped, and the bridge placed inside the head's opening tag (a quoted
//// `>` in an attribute), before the doctype, or anywhere it changes the
//// page's own bytes. Both are pure functions over generated paths and
//// pages.

import albedo_ext_artifacts/frame
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/ledger
import albedo_property
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/uri
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

fn artifact(entry: String) -> ledger.Artifact {
  ledger_sql.ArtifactRow("id", "key", "title", 2, 2, entry, "", "", 0, 0, 0)
}

fn segment() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return(" "),
      qcheck.return("?"),
      qcheck.return("#"),
      qcheck.return("%"),
      qcheck.return("%20"),
      qcheck.return("+"),
      qcheck.return("&"),
      qcheck.return("λ"),
      qcheck.return("🐺"),
      qcheck.return("."),
      qcheck.return("index.html"),
      qcheck.map(qcheck.printable_ascii_codepoint(), fn(point) {
        string.from_utf_codepoints([point])
      }),
    ])
  use pieces <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 4)))
  string.concat(pieces) |> string.replace("/", "_")
}

pub fn an_entry_path_survives_its_address_test() -> Nil {
  use segments <- albedo_property.run(
    500,
    qcheck.generic_list(segment(), qcheck.bounded_int(1, 4)),
  )
  let entry = string.join(segments, "/")
  let version = ledger.Version(1, entry, [], None, 0, 0)
  let address = frame.address(artifact(entry), Some(version))
  let assert Ok(path) = case string.split_once(address, "/frame/id.key/1/") {
    Ok(#("", path)) -> Ok(path)
    _ -> Error(Nil)
  }
  // Folders stay folders, and each decodes back to its own name.
  let decoded =
    string.split(path, "/")
    |> list.map(fn(part) {
      let assert Ok(text) = uri.percent_decode(part)
      text
    })
  assert decoded == segments
  // Nothing a browser or router would read as a query, fragment or space.
  list.each([" ", "?", "#"], fn(raw) {
    assert !string.contains(path, raw)
  })
  assert frame.address(artifact(entry), None) == "/frame/id.key/latest/"
}

/// The worked example: reserved characters in a folder and a file name.
pub fn pinned_address_keeps_reserved_characters_in_the_entry_path_test() -> Nil {
  let entry = "a folder/x?#λ%.html"
  let version = ledger.Version(1, entry, [], None, 0, 0)
  assert frame.address(artifact(entry), Some(version))
    == "/frame/id.key/1/a%20folder/x%3F%23%CE%BB%25.html"
}

type Page {
  Page(
    before: String,
    doctype: Option(String),
    head: Option(String),
    after: String,
  )
}

fn mixed_case(word: String) -> Generator(String) {
  let letters = string.to_graphemes(word)
  use upper <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.bool(),
    list.length(letters),
  ))
  list.zip(letters, upper)
  |> list.map(fn(pair) {
    case pair.1 {
      True -> string.uppercase(pair.0)
      False -> pair.0
    }
  })
  |> string.concat
}

fn attribute() -> Generator(String) {
  qcheck.from_generators(qcheck.return(""), [
    qcheck.return(" lang=en"),
    qcheck.return(" data-a='>'"),
    qcheck.return(" data-b=\">\""),
    qcheck.return(" data-c=\"'>'\""),
    qcheck.return("\n data-d='\">\"'"),
    qcheck.return("\tprofile=x"),
  ])
}

fn page() -> Generator(Page) {
  let space =
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return("  \n"),
      qcheck.return("\u{FEFF}"),
      qcheck.return("\u{FEFF}\t"),
    ])
  use before <- qcheck.bind(space)
  use doctype <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(mixed_case("doctype"), fn(word) {
        Some("<!" <> word <> " html>")
      }),
      qcheck.return(Some("<!DOCTYPE html PUBLIC \"a>b\">")),
    ]),
  )
  use head <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [
      {
        use word <- qcheck.bind(mixed_case("head"))
        use attributes <- qcheck.map(qcheck.generic_list(
          attribute(),
          qcheck.bounded_int(0, 3),
        ))
        Some("<" <> word <> string.concat(attributes) <> ">")
      },
    ]),
  )
  use after <- qcheck.map(
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return("<title>t</title></head><body>é</body>"),
      qcheck.return("<header>x</header>"),
      qcheck.return("<p>héad > <hea d></p>"),
    ]),
  )
  Page(before, doctype, head, after)
}

pub fn the_bridge_follows_the_head_opening_tag_and_changes_nothing_else_test() -> Nil {
  use page <- albedo_property.run(500, page())
  let doctype = option.unwrap(page.doctype, "")
  // Before the head: on the html element, which may hold a `<header>`-like
  // tag only after the head.
  let prefix = case page.head {
    Some(head) -> page.before <> doctype <> "<html>" <> head
    None -> page.before <> doctype
  }
  let html = prefix <> page.after
  let injected =
    frame.inject(
      <<html:utf8>>,
      "/* bridge */",
      artifact("i.html"),
      1,
      False,
      "{}",
    )
  // The script sits right after the head's opening tag, or after the
  // doctype when there is no head, or first of all.
  let at = case page.head, page.doctype {
    Some(_), _ -> string.byte_size(prefix)
    None, Some(_) -> string.byte_size(page.before <> doctype)
    None, None -> 0
  }
  let assert Ok(start) = bit_array.slice(injected, 0, at)
  assert start == <<html:utf8>> |> slice(0, at)
  let assert Ok(rest) =
    bit_array.slice(injected, at, bit_array.byte_size(injected) - at)
  let assert Ok(rest) = bit_array.to_string(rest)
  assert string.starts_with(rest, "<script>window.__albedo=")
  let assert Ok(#(_, tail)) = string.split_once(rest, "\n</script>")
  assert <<start:bits, tail:utf8>> == <<html:utf8>>
}

fn slice(bytes: BitArray, from: Int, size: Int) -> BitArray {
  let assert Ok(part) = bit_array.slice(bytes, from, size)
  part
}

/// The worked example: quoted `>` in the head's attributes.
pub fn bridge_follows_the_whole_head_opening_tag_test() -> Nil {
  let opening = "<!doctype html><html><head data-single='>' data-double=\">\">"
  let page = opening <> "<script>window.example=1</script></head></html>"
  let assert Ok(injected) =
    frame.inject(
      <<page:utf8>>,
      "/* bridge */",
      artifact("i.html"),
      1,
      False,
      "{}",
    )
    |> bit_array.to_string
  assert string.starts_with(injected, opening <> "<script>window.__albedo=")
}
