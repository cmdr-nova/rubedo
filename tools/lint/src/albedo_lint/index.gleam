//// What the rules need to know about the checkout and glinter does not tell
//// a module rule: which file a module came from, which extension created
//// each table and owns each Erlang module, and which tables each extension
//// declares and which core tables it reads.

import albedo_lint/capabilities
import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/string
import simplifile

pub type Index {
  Index(
    /// A module's source text to its path under the project, such as
    /// `src/albedo/clock.gleam`. glinter hands a module rule the source and
    /// not the path.
    paths: Dict(String, List(String)),
    /// Each table created inside one extension to that extension's name.
    table_owners: Dict(String, String),
    /// Erlang module names to their owning extension.
    native_owners: Dict(String, String),
    /// Erlang modules whose source lives under `src/albedo/daemon`.
    daemon_natives: List(String),
    /// Each extension directory's declared tables: the string elements of
    /// every `pub const tables` list in a Gleam module under it.
    declared: Dict(String, List(String)),
    /// Each extension directory's declared core reads: the string elements
    /// of every `pub const reads` list in a Gleam module under it.
    reads: Dict(String, List(String)),
    /// Each extension directory with a `pub const uses`, to the constructor
    /// names in every such list in a Gleam module under it. A directory
    /// without one is absent.
    uses: Dict(String, List(String)),
    /// The capability table `sdk/capability` declares.
    capabilities: capabilities.Table,
    /// The capabilities each extension directory's modules read from the
    /// contexts the host passes (`albedo_lint/capabilities`).
    used: Dict(String, List(String)),
  )
}

pub fn build(root: String) -> Index {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  let files =
    list.append(gleam_files(prefix <> "src"), gleam_files(prefix <> "test"))
    |> list.filter_map(fn(file) {
      case simplifile.read(file) {
        Ok(source) ->
          Ok(#(string.drop_start(file, string.length(prefix)), source))
        Error(_) -> Error(Nil)
      }
    })
  let table =
    list.find_map(files, fn(file) {
      case file.0 == capabilities.source {
        True -> glance.module(file.1) |> result.replace_error(Nil)
        False -> Error(Nil)
      }
    })
    |> result.map(capabilities.table)
    |> result.unwrap(capabilities.Table([], [], []))
  Index(
    paths: list.fold(files, dict.new(), fn(paths, file) {
      dict.insert(paths, file.1, [
        file.0,
        ..result.unwrap(dict.get(paths, file.1), [])
      ])
    }),
    table_owners: owned_tables(files),
    native_owners: owned_natives(prefix),
    daemon_natives: daemon_natives(prefix),
    declared: declarations(files, "tables"),
    reads: declarations(files, "reads"),
    uses: used_declarations(files),
    capabilities: table,
    used: capability_reads(files, table),
  )
}

/// Whether the extension named `extension` has a `pub const uses`.
pub fn declares_uses(index: Index, extension: String) -> Bool {
  dict.has_key(index.uses, extension)
}

/// The capabilities the extension named `extension` declares it uses.
pub fn uses_by(index: Index, extension: String) -> List(String) {
  dict.get(index.uses, extension) |> result.unwrap([])
}

/// The capabilities the extension named `extension` reads anywhere in its
/// directory.
pub fn used_by(index: Index, extension: String) -> List(String) {
  dict.get(index.used, extension) |> result.unwrap([])
}

fn used_declarations(
  files: List(#(String, String)),
) -> Dict(String, List(String)) {
  list.fold(files, dict.new(), fn(declared, file) {
    case extension_of(file.0), string.contains(file.1, "const uses") {
      Ok(extension), True ->
        case glance.module(file.1) {
          Ok(module) ->
            case capabilities.has_constant(module, "uses") {
              True ->
                dict.insert(
                  declared,
                  extension,
                  list.append(
                    declared_by_dict(declared, extension),
                    capabilities.declared(module, "uses")
                      |> list.map(fn(element) { element.0 }),
                  ),
                )
              False -> declared
            }
          Error(_) -> declared
        }
      _, _ -> declared
    }
  })
}

fn capability_reads(
  files: List(#(String, String)),
  table: capabilities.Table,
) -> Dict(String, List(String)) {
  list.fold(files, dict.new(), fn(used, file) {
    case extension_of(file.0), glance.module(file.1) {
      Ok(extension), Ok(module) ->
        dict.insert(
          used,
          extension,
          capabilities.reads(module, table)
            |> list.map(fn(read) { read.capability })
            |> list.append(declared_by_dict(used, extension), _)
            |> list.unique,
        )
      _, _ -> used
    }
  })
}

/// The tables the extension named `extension` declares.
pub fn declared_by(index: Index, extension: String) -> List(String) {
  dict.get(index.declared, extension) |> result.unwrap([])
}

/// The core tables the extension named `extension` declares it reads.
pub fn reads_by(index: Index, extension: String) -> List(String) {
  dict.get(index.reads, extension) |> result.unwrap([])
}

/// The string elements of each extension module's `pub const <constant>`
/// list, collected per extension directory. A value that is not a list of
/// string literals declares nothing, and the table ownership rule then
/// reports the tables the extension uses.
fn declarations(
  files: List(#(String, String)),
  constant: String,
) -> Dict(String, List(String)) {
  list.fold(files, dict.new(), fn(declared, file) {
    case extension_of(file.0), string.contains(file.1, "const " <> constant) {
      Ok(extension), True -> {
        let tables = case glance.module(file.1) {
          Ok(module) ->
            declared_list(module, constant)
            |> list.map(fn(element) { element.0 })
          Error(_) -> []
        }
        dict.insert(
          declared,
          extension,
          list.append(declared_by_dict(declared, extension), tables),
        )
      }
      _, _ -> declared
    }
  })
}

/// The string elements of `module`'s `pub const <constant>` list, with
/// where each is written.
pub fn declared_list(
  module: glance.Module,
  constant: String,
) -> List(#(String, glance.Span)) {
  list.flat_map(module.constants, fn(definition) {
    case definition.definition {
      glance.Constant(
        name:,
        publicity: glance.Public,
        value: glance.List(_, elements, _),
        ..,
      )
        if name == constant
      ->
        list.filter_map(elements, fn(element) {
          case element {
            glance.String(location, table) -> Ok(#(table, location))
            _ -> Error(Nil)
          }
        })
      _ -> []
    }
  })
}

fn declared_by_dict(
  declared: Dict(String, List(String)),
  extension: String,
) -> List(String) {
  dict.get(declared, extension) |> result.unwrap([])
}

/// The path of the file a module's source was read from, or an empty one.
pub fn path_of(index: Index, source: String) -> String {
  case dict.get(index.paths, source) {
    Ok(paths) -> list.first(paths) |> result.unwrap("")
    Error(_) -> ""
  }
}

/// Every path whose file has this source text.
pub fn paths_of(index: Index, source: String) -> List(String) {
  dict.get(index.paths, source) |> result.unwrap([])
}

/// The extension a path belongs to, when it is inside one.
pub fn extension_of(path: String) -> Result(String, Nil) {
  case string.split(path, "src/albedo/harness/extensions/") {
    ["", rest] ->
      case string.split(rest, "/") {
        [name, _, ..] -> Ok(name)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn gleam_files(directory: String) -> List(String) {
  case simplifile.get_files(directory) {
    Ok(files) -> list.filter(files, string.ends_with(_, ".gleam"))
    Error(_) -> []
  }
}

fn owned_tables(files: List(#(String, String))) -> Dict(String, String) {
  list.flat_map(files, fn(file) {
    case extension_of(file.0) {
      Ok(extension) ->
        created_tables(file.1)
        |> list.map(fn(table) { #(table, extension) })
      Error(_) -> []
    }
  })
  |> dict.from_list
}

fn created_tables(source: String) -> List(String) {
  let lowered = string.lowercase(source)
  case string.split(lowered, "create table ") {
    [] -> []
    [_, ..after] ->
      list.filter_map(after, fn(piece) {
        let name =
          string.replace(piece, "if not exists ", "")
          |> string.trim_start
          |> identifier
        case name {
          "" -> Error(Nil)
          name -> Ok(name)
        }
      })
  }
}

/// The identifier a string starts with.
pub fn identifier(text: String) -> String {
  string.to_graphemes(text)
  |> list.take_while(fn(character) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789_", character)
  })
  |> string.concat
}

fn owned_natives(prefix: String) -> Dict(String, String) {
  case simplifile.get_files(prefix <> "src/albedo/harness/extensions") {
    Error(_) -> dict.new()
    Ok(files) ->
      files
      |> list.filter(string.ends_with(_, ".erl"))
      |> list.filter_map(fn(file) {
        use extension <- result.try(
          extension_of(string.drop_start(file, string.length(prefix))),
        )
        let name = string.split(file, "/") |> list.last |> result.unwrap("")
        Ok(#(string.drop_end(name, 4), extension))
      })
      |> dict.from_list
  }
}

fn daemon_natives(prefix: String) -> List(String) {
  case simplifile.get_files(prefix <> "src/albedo/daemon") {
    Error(_) -> []
    Ok(files) ->
      files
      |> list.filter(string.ends_with(_, ".erl"))
      |> list.map(fn(file) {
        string.split(file, "/")
        |> list.last
        |> result.unwrap("")
        |> string.drop_end(4)
      })
  }
}

/// Every extension owner of this source, including identical files.
pub fn extensions_of(index: Index, source: String) -> List(String) {
  paths_of(index, source)
  |> list.filter_map(extension_of)
  |> list.unique
}
