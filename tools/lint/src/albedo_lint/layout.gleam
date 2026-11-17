//// Where the lint finds albedo's code: which project a file belongs to, the
//// module it defines, and the extension that owns it. Rules and the index
//// decide by module path through these functions, never by a fixed file
//// path, so a module moved into a workspace package with its name kept is
//// still found and still checked (robot-docs/gleam-lint.md, "Code in
//// workspace packages").

import gleam/list
import gleam/result
import gleam/string

/// The directories under the project root that hold one Gleam project per
/// subdirectory, each with a `gleam.toml`.
pub const workspaces = ["packages"]

/// The module that installs every extension. It is the only core module that
/// may import an extension's modules, and it calls their constructors.
pub const registry = "albedo/harness/extensions"

/// The directory, as a module path prefix, that holds the extensions that
/// still live in albedo or kept their names when they moved.
const extensions = "albedo/harness/extensions/"

/// The SDK package's top module. Its other modules sit under it, as
/// `albedo_sdk/<name>`.
pub const sdk = "albedo_sdk"

/// The module path prefix of the SDK modules not yet renamed to
/// `albedo_sdk/<name>`. They kept it when the SDK moved into its package;
/// later steps rename the rest, and this prefix goes with the last of them
/// (robot-docs/workspace-packages.md, "Current packages").
pub const unrenamed_sdk = "albedo/harness/sdk/"

/// The name prefix of an extension package, `albedo_ext_<directory>`, and of
/// its modules once they take the package's name.
pub const extension_package = "albedo_ext_"

/// The module path a first-party source file defines: `src/a/b.gleam` and
/// `packages/<name>/src/a/b.gleam` both define `a/b`. An Erlang file is
/// named the same way, `src/a/c.erl` as `a/c`. A test, or a file outside
/// every project's `src/`, defines none.
pub fn module_of(path: String) -> Result(String, Nil) {
  use within <- result.try(case string.split(path, "/") {
    ["src", ..rest] -> Ok(rest)
    [workspace, _, "src", ..rest] ->
      case list.contains(workspaces, workspace) {
        True -> Ok(rest)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  })
  let joined = string.join(within, "/")
  case string.ends_with(joined, ".gleam"), string.ends_with(joined, ".erl") {
    True, _ -> Ok(string.drop_end(joined, 6))
    _, True -> Ok(string.drop_end(joined, 4))
    _, _ -> Error(Nil)
  }
}

/// Whether `path` is first-party source rather than a test: a module under
/// albedo's `src/` or a workspace package's.
pub fn is_source(path: String) -> Bool {
  result.is_ok(module_of(path))
}

/// The workspace package directory a path is inside, such as
/// `packages/albedo_clock`, with the package's own directory name.
pub fn package_of(path: String) -> Result(#(String, String), Nil) {
  case string.split(path, "/") {
    [workspace, name, _, ..] ->
      case list.contains(workspaces, workspace) {
        True -> Ok(#(workspace <> "/" <> name, name))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The extension a source file belongs to. Every source of an extension
/// package `albedo_ext_<name>` belongs to `<name>`, its Erlang bindings
/// included; any other source belongs to the extension its module path
/// names (`extension_of_module`).
pub fn extension_of(path: String) -> Result(String, Nil) {
  use module <- result.try(module_of(path))
  case package_of(path) {
    Ok(#(_, name)) ->
      case string.starts_with(name, extension_package) {
        True -> Ok(string.drop_start(name, string.length(extension_package)))
        False -> extension_of_module(module)
      }
    Error(Nil) -> extension_of_module(module)
  }
}

/// The extension a module belongs to by its name: `<name>` for a module
/// under `albedo/harness/extensions/<name>/`, and for `albedo_ext_<name>` and
/// the modules under it.
pub fn extension_of_module(module: String) -> Result(String, Nil) {
  case string.split_once(module, extensions) {
    Ok(#("", rest)) ->
      case string.split(rest, "/") {
        [name, _, ..] -> Ok(name)
        _ -> Error(Nil)
      }
    _ -> {
      let top = string.split(module, "/") |> list.first |> result.unwrap("")
      case string.starts_with(top, extension_package) {
        True -> Ok(string.drop_start(top, string.length(extension_package)))
        False -> Error(Nil)
      }
    }
  }
}

/// Whether `path` is the source of an SDK module, wherever it lives.
pub fn is_sdk(path: String) -> Bool {
  case module_of(path) {
    Ok(module) -> is_sdk_module(module)
    Error(Nil) -> False
  }
}

/// Whether `module` is one of the SDK's: `albedo_sdk`, a module under it, or
/// one that still has its `albedo/harness/sdk/` name.
pub fn is_sdk_module(module: String) -> Bool {
  within(module, sdk)
  || within(module, sdk <> "/")
  || within(module, unrenamed_sdk)
}

/// Whether `path` is the extension registry's source, wherever it lives.
pub fn is_registry(path: String) -> Bool {
  module_of(path) == Ok(registry)
}

/// Whether `module` is under the module path prefix `prefix`, such as
/// `albedo_sdk/`, or is the module `prefix` names when it has no
/// trailing slash.
pub fn within(module: String, prefix: String) -> Bool {
  case string.ends_with(prefix, "/") {
    True -> string.starts_with(module, prefix)
    False -> module == prefix
  }
}
