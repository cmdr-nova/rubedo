//// Github linguist's languages: what a file is written in, by its name, and
//// what linguist calls and colours that language. The table is
//// `priv/linguist/languages.yml`, parsed with yamerl the first time a
//// language is asked for and kept in a persistent term from then on.

import albedo_bytes/term
import albedo_bytes/text as native_text
import albedo_protect
import albedo_sdk/priv
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Linguist's kinds; its language bar counts only programming and markup.
pub type Kind {
  Programming
  Markup
  Data
  Prose
}

pub type Language {
  Language(
    name: String,
    kind: Kind,
    /// Linguist's own `#RRGGBB`, when it gives one.
    color: Option(String),
    /// The language this one counts towards in statistics, such as TSX
    /// towards TypeScript.
    group: Option(String),
  )
}

/// The language of a file, by its base name.
pub fn detect(file_name: String) -> Option(Language) {
  let Table(names:, filenames:, extensions:) = table()
  case dict.get(filenames, file_name) {
    Ok(name) -> dict.get(names, name) |> option.from_result
    Error(Nil) -> by_extension(string.lowercase(file_name), names, extensions)
  }
}

/// The language linguist calls `name`.
pub fn named(name: String) -> Option(Language) {
  dict.get(table().names, name) |> option.from_result
}

/// Whether github's language bar counts the language.
pub fn counted(language: Language) -> Bool {
  language.kind == Programming || language.kind == Markup
}

/// Languages by name, and the language name each exact file name and
/// lowercased extension claims.
type Table {
  Table(
    names: Dict(String, Language),
    filenames: Dict(String, String),
    extensions: Dict(String, String),
  )
}

/// The file's language by its longest known extension.
fn by_extension(
  lower: String,
  names: Dict(String, Language),
  extensions: Dict(String, String),
) -> Option(Language) {
  let parts = string.split(lower, ".")
  int.range(1, list.length(parts), [], fn(suffixes, index) {
    ["." <> string.join(list.drop(parts, index), "."), ..suffixes]
  })
  |> list.reverse
  |> list.find_map(dict.get(extensions, _))
  |> result.try(dict.get(names, _))
  |> option.from_result
}

type TableKey {
  LanguagesTable
}

/// The table, loaded once. A table that will not load is not retried for
/// every file.
fn table() -> Table {
  case cached(LanguagesTable, None) {
    Some(table) -> table
    None -> {
      let table =
        albedo_protect.attempt(load)
        |> result.replace_error(Nil)
        |> result.flatten
        |> result.unwrap(Table(dict.new(), dict.new(), dict.new()))
      let _ = cache(LanguagesTable, Some(table))
      table
    }
  }
}

/// Several languages can claim one extension (`.h` is C, C++ and
/// Objective-C), and linguist settles that with heuristics over the content.
/// Here a fixed ranking settles it instead, the same way every time: a
/// popular language (linguist's popular.yml) whose primary (first-listed)
/// extension it is, then a language named like it (`.yaml` is YAML), then any
/// primary claim, then popular languages, then the language listing more
/// extensions, then file order.
fn load() -> Result(Table, Nil) {
  let _ = ensure_all_started(atom.create("yamerl"))
  use directory <- result.try(priv.shipped("linguist") |> option.to_result(Nil))
  let options = [Schema(atom.create("failsafe")), NodeMods([])]
  let document = parse_file(directory <> "/languages.yml", options)
  let popular = parse_file(directory <> "/popular.yml", options)
  use document <- result.try(single_list(document))
  use popular <- result.try(single_list(popular))
  let popular = list.map(popular, text)
  let languages =
    list.filter_map(document, fn(entry) {
      case is_tuple(entry) && tuple_size(entry) == 2 {
        True -> {
          let fields = element(2, entry)
          case is_list(fields) {
            True -> Ok(language(text(element(1, entry)), fields))
            False -> Error(Nil)
          }
        }
        False -> Error(Nil)
      }
    })
  let names =
    dict.from_list(list.map(languages, fn(entry) { #(entry.0.name, entry.0) }))
  let filenames =
    claim(
      list.flat_map(languages, fn(entry) {
        list.map(entry.1, fn(file) { #(file, entry.0.name) })
      }),
    )
  let candidates =
    languages
    |> list.index_map(fn(entry, index) {
      let #(language, _, extensions) = entry
      let count = list.length(extensions)
      list.map(extensions, fn(extension) {
        #(
          extension,
          rank(
            language.name,
            extension,
            list.first(extensions) == Ok(extension),
            popular,
            count,
            index + 1,
          ),
          language.name,
        )
      })
    })
    |> list.flatten
    |> term.sort
  let extensions =
    claim(list.map(candidates, fn(candidate) { #(candidate.0, candidate.2) }))
  Ok(Table(names, filenames, extensions))
}

/// Smaller ranks first; `False` sorts before `True`.
fn rank(
  name: String,
  extension: String,
  primary: Bool,
  popular: List(String),
  count: Int,
  index: Int,
) -> #(Bool, Bool, Bool, Bool, Int, Int) {
  let popular = list.contains(popular, name)
  let named = extension == "." <> string.lowercase(name)
  #(!{ popular && primary }, !named, !primary, !popular, -count, index)
}

/// The first claim of a key wins.
fn claim(pairs: List(#(String, String))) -> Dict(String, String) {
  list.fold(pairs, dict.new(), fn(claimed, pair) {
    case dict.has_key(claimed, pair.0) {
      True -> claimed
      False -> dict.insert(claimed, pair.0, pair.1)
    }
  })
}

/// The language, its file names, and its lowercased extensions.
fn language(
  name: String,
  fields: Dynamic,
) -> #(Language, List(String), List(String)) {
  let kind = case field(fields, "type") {
    Some(value) ->
      case text(value) {
        "programming" -> Programming
        "markup" -> Markup
        "prose" -> Prose
        _ -> Data
      }
    None -> Data
  }
  let strings = fn(key) {
    case field(fields, key) {
      Some(values) ->
        decode.run(values, decode.list(decode.dynamic))
        |> result.unwrap([])
        |> list.map(text)
      None -> []
    }
  }
  #(
    Language(
      name,
      kind,
      field(fields, "color") |> option.map(text),
      field(fields, "group") |> option.map(text),
    ),
    strings("filenames"),
    list.map(strings("extensions"), string.lowercase),
  )
}

fn field(fields: Dynamic, key: String) -> Option(Dynamic) {
  let value = get_value(charlist(key), fields, undefined())
  case value == undefined() {
    True -> None
    False -> Some(value)
  }
}

/// The one document a yamerl file holds, as a list.
fn single_list(documents: List(Dynamic)) -> Result(List(Dynamic), Nil) {
  case documents {
    [document] ->
      case is_list(document) {
        True -> Ok(as_list(document))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// yamerl_constr options, spelled as its `{Name, Value}` tuples.
type ParseOption {
  Schema(atom.Atom)
  NodeMods(List(Dynamic))
}

@external(erlang, "persistent_term", "get")
fn cached(key: TableKey, default: Option(Table)) -> Option(Table)

@external(erlang, "persistent_term", "put")
fn cache(key: TableKey, table: Option(Table)) -> Dynamic

@external(erlang, "application", "ensure_all_started")
fn ensure_all_started(application: atom.Atom) -> Dynamic

@external(erlang, "yamerl_constr", "file")
fn parse_file(path: String, options: List(ParseOption)) -> List(Dynamic)

@external(erlang, "proplists", "get_value")
fn get_value(key: Dynamic, fields: Dynamic, default: Dynamic) -> Dynamic

@external(erlang, "unicode", "characters_to_list")
fn charlist(text: String) -> Dynamic

/// yamerl's strings are character lists.
fn text(characters: Dynamic) -> String {
  let assert Ok(decoded) = native_text.to_string(characters)
  decoded
}

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_size")
fn tuple_size(value: Dynamic) -> Int

@external(erlang, "erlang", "element")
fn element(position: Int, tuple: Dynamic) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_list(value: Dynamic) -> List(Dynamic)
