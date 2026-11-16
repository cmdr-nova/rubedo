//// What the rules need to know about the checkout and glinter does not tell
//// a module rule: which file a module came from, which extension created
//// each table and owns each Erlang module, and which tables each extension
//// declares.
////
//// glinter lints each module in a process of its own and copies every
//// rule's closure into it, one copy per rule, since a copy between
//// processes shares nothing. An index a closure held would be copied for
//// each rule and module: 14 rules over 737 modules made about 2.8 GB of
//// copies. So `Index` is a handle to facts kept in `persistent_term`,
//// which a process reads in place.

import albedo_lint/capabilities
import albedo_lint/capability_table
import albedo_lint/extension_uses.{type Constructor, type Owner}
import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string
import simplifile

/// A handle to an index `build` made. Copying it copies no facts.
pub opaque type Index {
  Index(key: #(String, Int))
}

type Facts {
  Facts(
    /// A module's source text to its path under the project, such as
    /// `src/albedo/shared.gleam` or
    /// `packages/albedo_clock/src/albedo_clock.gleam`. glinter hands a module
    /// rule the source and not the path.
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
    /// Each extension directory's `extension.Extension` constructors, with
    /// the capabilities each declares in `uses`, or `Error(Nil)` when its
    /// `uses` is neither `[]` nor a capability constant in the directory.
    extensions: Dict(String, List(#(Constructor, Result(List(String), Nil)))),
    /// Each extension module's definitions that another module of its
    /// directory references, by module path.
    external: Dict(String, List(String)),
    /// Each extension module's definitions that code outside its directory
    /// reaches, other than the extension registry, by module path.
    outside: Dict(String, List(String)),
    /// The extension directories with a module that moves plugins between
    /// `Extension` values (`extension_uses.moves_plugins`).
    moved: List(String),
    /// The capability table the SDK's source declares.
    capabilities: capability_table.Table,
    /// The capabilities each extension directory's modules read from the
    /// contexts the host passes (`albedo_lint/capabilities`), with the
    /// extensions each read runs under (`albedo_lint/extension_uses`).
    used: Dict(String, List(#(Owner, String))),
  )
}

/// Builds the index of the project at `root`, runs `body` with it, and
/// releases the index's shared data once `body` returns, so repeated builds
/// in one VM (fixture tests) do not accumulate. The handle must not outlive
/// `body`.
pub fn scoped(root: String, body: fn(Index) -> a) -> a {
  let index = build(root)
  let result = body(index)
  persistent_term_erase(index.key)
  result
}

fn build(root: String) -> Index {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  let files =
    list.flatten([
      gleam_files(prefix <> "src"),
      gleam_files(prefix <> "test"),
      package_files(prefix),
    ])
    |> list.filter_map(fn(file) {
      case simplifile.read(file) {
        Ok(source) ->
          Ok(#(string.drop_start(file, string.length(prefix)), source))
        Error(_) -> Error(Nil)
      }
    })
  let table = capability_table.load(files)
  let parsed = extension_modules(files)
  let references =
    list.map(parsed, fn(file) {
      #(file.path, extension_uses.definition_references(file.module))
    })
    |> dict.from_list
  let external = external_references(parsed, references)
  let outside = outside_reached(files, parsed, references)
  let moved =
    list.filter_map(parsed, fn(file) {
      case extension_uses.moves_plugins(file.module) {
        True -> Ok(file.directory)
        False -> Error(Nil)
      }
    })
    |> list.unique
  let key = #("albedo_lint/index", unique_integer())
  persistent_term_put(
    key,
    Facts(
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
      extensions: constructors(parsed),
      external:,
      outside:,
      moved:,
      capabilities: table,
      used: capability_reads(parsed, external, outside, moved, table),
    ),
  )
  Index(key)
}

fn facts(index: Index) -> Facts {
  persistent_term_get(index.key)
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

/// `persistent_term:put/2` returns `ok`, which no caller reads.
@external(erlang, "persistent_term", "put")
fn persistent_term_put(key: #(String, Int), facts: Facts) -> Stored

type Stored

/// `persistent_term:erase/1` returns whether the key existed, which no caller
/// reads.
@external(erlang, "persistent_term", "erase")
fn persistent_term_erase(key: #(String, Int)) -> Bool

@external(erlang, "persistent_term", "get")
fn persistent_term_get(key: #(String, Int)) -> Facts

/// The capability table the SDK's source declares.
pub fn capabilities(index: Index) -> capability_table.Table {
  facts(index).capabilities
}

/// The extension that owns the Erlang module `native`.
pub fn native_owner(index: Index, native: String) -> Result(String, Nil) {
  dict.get(facts(index).native_owners, native)
}

/// Whether the Erlang module `native` lives under `src/albedo/daemon`.
pub fn is_daemon_native(index: Index, native: String) -> Bool {
  list.contains(facts(index).daemon_natives, native)
}

/// Each table created inside one extension to that extension's name.
pub fn table_owners(index: Index) -> Dict(String, String) {
  facts(index).table_owners
}

/// A parsed module in an extension directory: its directory, its module
/// path, and its syntax.
type Parsed {
  Parsed(directory: String, path: String, module: glance.Module)
}

fn extension_modules(files: List(#(String, String))) -> List(Parsed) {
  list.filter_map(files, fn(file) {
    use directory <- result.try(extension_of(file.0))
    use module <- result.map(glance.module(file.1) |> result.replace_error(Nil))
    Parsed(directory, extension_uses.module_path(file.0), module)
  })
}

/// The constructors in the extension directory `directory`, with what each
/// declares.
pub fn extensions_in(
  index: Index,
  directory: String,
) -> List(#(Constructor, Result(List(String), Nil))) {
  dict.get(facts(index).extensions, directory) |> result.unwrap([])
}

/// The definitions of the module at module path `path` that another module
/// of its extension directory references.
pub fn external_of(index: Index, path: String) -> List(String) {
  dict.get(facts(index).external, path) |> result.unwrap([])
}

/// The capabilities the modules of the extension directory `directory`
/// read, with the extensions each read runs under.
pub fn used_in(index: Index, directory: String) -> List(#(Owner, String)) {
  dict.get(facts(index).used, directory) |> result.unwrap([])
}

/// The module that registers every extension. It is the only core module
/// that may import an extension's modules, and it calls their constructors,
/// so its references are not code another extension runs. The capability
/// rule forbids it to move plugins between `Extension` values.
pub const registry = "src/albedo/harness/extensions.gleam"

/// The definitions of the module at module path `path` that code outside
/// its extension directory reaches.
pub fn outside_of(index: Index, path: String) -> List(String) {
  dict.get(facts(index).outside, path) |> result.unwrap([])
}

/// Whether a module of the extension directory `directory` moves plugins
/// between `Extension` values.
pub fn moved_in(index: Index, directory: String) -> Bool {
  list.contains(facts(index).moved, directory)
}

fn external_references(
  parsed: List(Parsed),
  references: Dict(String, List(#(String, List(#(String, String))))),
) -> Dict(String, List(String)) {
  list.map(parsed, fn(target) {
    #(
      target.path,
      list.flat_map(parsed, fn(other) {
        case other.directory == target.directory && other.path != target.path {
          True ->
            dict.get(references, other.path)
            |> result.unwrap([])
            |> list.flat_map(fn(definition) { definition.1 })
            |> list.filter_map(fn(reference) {
              case reference.0 == target.path {
                True -> Ok(reference.1)
                False -> Error(Nil)
              }
            })
          False -> []
        }
      })
        |> list.unique,
    )
  })
  |> dict.from_list
}

/// The extension definitions code outside their directory reaches: each one
/// another extension directory or a core module other than the registry
/// references, and everything those reach, within their module or through
/// references to other extension modules.
fn outside_reached(
  files: List(#(String, String)),
  parsed: List(Parsed),
  references: Dict(String, List(#(String, List(#(String, String))))),
) -> Dict(String, List(String)) {
  let directories =
    list.map(parsed, fn(file) { #(file.path, file.directory) })
    |> dict.from_list
  let from_extensions =
    list.flat_map(parsed, fn(file) {
      dict.get(references, file.path)
      |> result.unwrap([])
      |> list.flat_map(fn(definition) { definition.1 })
      |> list.filter(fn(reference) {
        case dict.get(directories, reference.0) {
          Ok(directory) -> directory != file.directory
          Error(Nil) -> False
        }
      })
    })
  let from_core =
    list.flat_map(files, fn(file) {
      case
        string.starts_with(file.0, "src/")
        && file.0 != registry
        && extension_of(file.0) == Error(Nil)
        && string.contains(file.1, "albedo/harness/extensions/")
      {
        True ->
          case glance.module(file.1) {
            Ok(module) ->
              extension_uses.definition_references(module)
              |> list.flat_map(fn(definition) { definition.1 })
              |> list.filter(fn(reference) {
                dict.has_key(directories, reference.0)
              })
            Error(_) -> []
          }
        False -> []
      }
    })
  let graphs =
    list.map(parsed, fn(file) {
      #(file.path, extension_uses.call_graph(file.module))
    })
    |> dict.from_list
  let edges = fn(reference: #(String, String)) {
    let #(path, name) = reference
    let local =
      dict.get(graphs, path)
      |> result.try(dict.get(_, name))
      |> result.unwrap([])
      |> list.map(fn(name) { #(path, name) })
    let across =
      dict.get(references, path)
      |> result.unwrap([])
      |> list.key_find(name)
      |> result.unwrap([])
      |> list.filter(fn(reference) { dict.has_key(directories, reference.0) })
    list.append(local, across)
  }
  reach_all(list.append(from_extensions, from_core), edges, set.new())
  |> set.to_list
  |> list.fold(dict.new(), fn(found, reference) {
    dict.insert(found, reference.0, [
      reference.1,
      ..dict.get(found, reference.0)
      |> result.unwrap([])
    ])
  })
}

fn reach_all(
  pending: List(#(String, String)),
  edges: fn(#(String, String)) -> List(#(String, String)),
  seen: Set(#(String, String)),
) -> Set(#(String, String)) {
  case pending {
    [] -> seen
    [next, ..rest] ->
      case set.contains(seen, next) {
        True -> reach_all(rest, edges, seen)
        False ->
          reach_all(
            list.append(edges(next), rest),
            edges,
            set.insert(seen, next),
          )
      }
  }
}

fn constructors(
  parsed: List(Parsed),
) -> Dict(String, List(#(Constructor, Result(List(String), Nil)))) {
  let constants =
    list.flat_map(parsed, fn(file) {
      extension_uses.capability_constants(file.module)
      |> list.map(fn(constant) {
        #(#(file.path, constant.0), list.map(constant.1, fn(entry) { entry.0 }))
      })
    })
    |> dict.from_list
  list.fold(parsed, dict.new(), fn(found, file) {
    let declared =
      extension_uses.constructors(file.module, file.path)
      |> list.map(fn(constructor) {
        let capabilities = case constructor.uses {
          extension_uses.NoUses -> Ok([])
          extension_uses.Constant(module:, name:) ->
            case extension_of("src/" <> module <> ".gleam") {
              Ok(directory) if directory == file.directory ->
                dict.get(constants, #(module, name))
              _ -> Error(Nil)
            }
          extension_uses.Unchecked -> Error(Nil)
        }
        #(constructor, capabilities)
      })
    dict.insert(
      found,
      file.directory,
      list.append(
        dict.get(found, file.directory) |> result.unwrap([]),
        declared,
      ),
    )
  })
}

fn capability_reads(
  parsed: List(Parsed),
  external: Dict(String, List(String)),
  outside: Dict(String, List(String)),
  moved: List(String),
  table: capability_table.Table,
) -> Dict(String, List(#(Owner, String))) {
  list.fold(parsed, dict.new(), fn(used, file) {
    let reads =
      extension_uses.attributed(
        file.module,
        table,
        extension_uses.constructors(file.module, file.path),
        dict.get(external, file.path) |> result.unwrap([]),
        dict.get(outside, file.path) |> result.unwrap([]),
        list.contains(moved, file.directory),
      )
      |> list.map(fn(entry: #(Owner, capabilities.Read)) {
        #(entry.0, { entry.1 }.capability)
      })
    dict.insert(
      used,
      file.directory,
      list.append(dict.get(used, file.directory) |> result.unwrap([]), reads)
        |> list.unique,
    )
  })
}

/// The tables the extension named `extension` declares.
pub fn declared_by(index: Index, extension: String) -> List(String) {
  dict.get(facts(index).declared, extension) |> result.unwrap([])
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
  case dict.get(facts(index).paths, source) {
    Ok(paths) -> list.first(paths) |> result.unwrap("")
    Error(_) -> ""
  }
}

/// Every path whose file has this source text.
pub fn paths_of(index: Index, source: String) -> List(String) {
  dict.get(facts(index).paths, source) |> result.unwrap([])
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

/// The Gleam sources and tests of each workspace package under `packages/`,
/// leaving out the dependencies each package's `build/` holds.
fn package_files(prefix: String) -> List(String) {
  workspace_packages(prefix)
  |> list.flat_map(fn(package) {
    list.append(
      gleam_files(prefix <> package <> "/src"),
      gleam_files(prefix <> package <> "/test"),
    )
  })
}

/// Each workspace package directory under the project, such as
/// `packages/albedo_clock`.
pub fn workspace_packages(prefix: String) -> List(String) {
  case simplifile.read_directory(prefix <> "packages") {
    Ok(names) ->
      names
      |> list.sort(string.compare)
      |> list.map(fn(name) { "packages/" <> name })
      |> list.filter(fn(package) {
        simplifile.is_file(prefix <> package <> "/gleam.toml") == Ok(True)
      })
    Error(_) -> []
  }
}

/// Whether `path` is first-party source rather than a test: a module under
/// `src/`, or under a workspace package's `src/`. The clock and text scalar
/// rules check both, since their owners are workspace packages.
pub fn is_source(path: String) -> Bool {
  case string.split(path, "/") {
    ["src", _, ..] -> True
    ["packages", _, "src", _, ..] -> True
    _ -> False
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
