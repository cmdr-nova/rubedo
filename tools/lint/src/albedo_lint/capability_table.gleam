//// What the capability lint knows about the SDK, read from the SDK's own
//// source so the lint and the host gate cannot drift apart
//// (robot-docs/gleam-lint.md, "Extension capability rule").
////
//// `sdk/capability` names the capabilities, the context fields that carry
//// each (`fields`), the SDK functions that grant one (`functions`), and
//// the SDK functions that read a session's history, which a handle bound
//// to that session may call without one (`session_functions`).
//// The context types are the types `fields` names, the storage handle
//// `storage.Storage` itself, and every public SDK record with a field that
//// holds one, such as `hook.Context` or `command.Invocation`: the host hands
//// each of them to extension code, with or without a capability field. The
//// SDK's public constructors and functions then say where the host calls
//// extension code with a context: an argument whose type is a function, or
//// an `Option` of one, taking a context first is a callback, and an
//// argument whose type is a list of `#(namespace, handler)` route tuples,
//// whose handler takes a context first, is a route list. Type aliases such
//// as `host.Route` are expanded, and a generic SDK type an argument
//// instantiates, such as `command.Command(command.Invocation)`, has its
//// type parameters bound, so its constructor's fields are callbacks too.

import albedo_lint/layout
import glance
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

/// The module that declares the capabilities. The table is found by module
/// path, in albedo's `src/` or a workspace package's, wherever its source
/// lives.
pub const capability_module = "albedo_sdk/capability"

/// The module and type of the storage handle the host passes extensions.
const handle = #("albedo_sdk/storage", "Storage")

/// `gleam/option`'s `Option`, through which a callback may be optional.
const option_type = #("gleam/option", "Option")

pub type Table {
  Table(
    /// The `Capability` type's constructors.
    names: List(String),
    /// Each gated context field: the context's message name, such as
    /// `extension.Daemon`, the field, and its capability.
    fields: List(#(String, String, String)),
    /// Each SDK function that grants a capability: module path, function
    /// name, capability.
    functions: List(#(String, String, String)),
    /// Each SDK function that reads a session's history and needs a
    /// capability only for a session its handle is not bound to: module
    /// path, function name, capability.
    session_functions: List(#(String, String, String)),
    /// The context types, by the name `fields` uses, that carry no
    /// `session` field. The host binds no session to their storage handle.
    sessionless: List(String),
    /// SDK record types with a field that `session_functions` names, such
    /// as `input.Inbox`'s `waiting`: the module, the type's name, and its
    /// name in messages, `alias.Type` as for contexts.
    holders: List(#(String, String, String)),
    /// Each such field: the holder's message name, the field, and the
    /// capability `session_functions` lists for it.
    held: List(#(String, String, String)),
    /// Context fields that hold one of `holders`: the context's message
    /// name, the field, and the holder's message name.
    context_holders: List(#(String, String, String)),
    /// The context types: the module that defines each, the type's name
    /// (also its constructor's), and the name `fields` uses.
    contexts: List(#(String, String, String)),
    /// Anonymous functions the SDK calls with a context: the module and
    /// name of the constructor or function they are passed to, the
    /// argument's position and label (`""` when it has none), and the
    /// context its first parameter receives.
    callbacks: List(#(String, String, Int, String, String)),
    /// Arguments that hold a list of host routes, laid out as `callbacks`,
    /// with the context each route's handler receives.
    route_lists: List(#(String, String, Int, String, String)),
    /// Type aliases for one host route: module path, alias name, and the
    /// context its handler receives.
    routes: List(#(String, String, String)),
    /// The source paths the table was read from.
    sources: List(String),
  )
}

/// What a module's imported names refer to.
pub type Names {
  Names(
    /// Module aliases to module paths.
    modules: Dict(String, String),
    /// Unqualified type and value imports to their module and name.
    unqualified: Dict(String, #(String, String)),
  )
}

/// The module aliases and unqualified imports `module` declares.
pub fn names(module: glance.Module) -> Names {
  list.fold(module.imports, Names(dict.new(), dict.new()), fn(names, item) {
    let imported = item.definition
    let alias = case imported.alias {
      Some(glance.Named(alias)) -> Ok(alias)
      Some(glance.Discarded(_)) -> Error(Nil)
      None ->
        string.split(imported.module, "/")
        |> list.last
    }
    let modules = case alias {
      Ok(alias) -> dict.insert(names.modules, alias, imported.module)
      Error(Nil) -> names.modules
    }
    let unqualified =
      list.fold(
        list.append(imported.unqualified_types, imported.unqualified_values),
        names.unqualified,
        fn(unqualified, name) {
          dict.insert(unqualified, option.unwrap(name.alias, name.name), #(
            imported.module,
            name.name,
          ))
        },
      )
    Names(modules:, unqualified:)
  })
}

/// The module and name a possibly qualified imported reference resolves
/// to.
pub fn lookup(
  names: Names,
  qualifier: Option(String),
  name: String,
) -> Result(#(String, String), Nil) {
  case qualifier {
    Some(alias) ->
      dict.get(names.modules, alias) |> result.map(fn(path) { #(path, name) })
    None -> dict.get(names.unqualified, name)
  }
}

/// The module path of a source path, `src/a/b.gleam` or
/// `packages/p/src/a/b.gleam` to `a/b`.
fn module_path(path: String) -> String {
  layout.module_of(path) |> result.unwrap(path)
}

/// The table of a project with no SDK, such as a lint fixture that defines
/// no extension.
pub fn empty() -> Table {
  Table([], [], [], [], [], [], [], [], [], [], [], [], [])
}

/// A parsed SDK module: its source path, module path, imports, and syntax.
type Sdk {
  Sdk(source: String, path: String, names: Names, module: glance.Module)
}

/// The table the SDK sources among `files` (source path and text) declare.
/// It is an error when no source defines `capability_module`, or it
/// declares no capabilities: the caller decides whether a project without
/// them may have an empty table.
pub fn load(files: List(#(String, String))) -> Result(Table, String) {
  let sources =
    list.filter_map(files, fn(file) {
      case string.ends_with(file.0, ".gleam"), layout.module_of(file.0) {
        True, Ok(module) -> Ok(#(module, file))
        _, _ -> Error(Nil)
      }
    })
    |> dict.from_list
  let parse = fn(module) {
    dict.get(sources, module)
    |> result.try(fn(file: #(String, String)) {
      glance.module(file.1)
      |> result.replace_error(Nil)
      |> result.map(fn(syntax) { Sdk(file.0, module, names(syntax), syntax) })
    })
  }
  case parse(capability_module) {
    Error(Nil) ->
      Error(
        "no source in src/ or a workspace package's src/ defines "
        <> capability_module,
      )
    Ok(capability) -> {
      let fields = triples(capability.module, "fields")
      let modules =
        dict.keys(sources)
        |> list.filter(layout.is_sdk_module)
        |> list.filter_map(parse)
        |> list.sort(fn(a, b) { string.compare(a.source, b.source) })
      // A module outside the SDK whose types the SDK's public arguments name
      // would hand extension code contexts too. The SDK names no core module
      // since its host services moved behind capabilities, so this finds
      // only workspace packages' modules, which carry no context, but it
      // keeps following any such reference.
      let modules =
        list.append(modules, list.filter_map(referenced(modules), parse))
      let #(contexts, modules) = contexts_of(fields, modules, parse)
      let contexts = list.append(contexts, handle_holders(modules, contexts))
      let found = Found(modules:, contexts:)
      let routes = route_aliases(found)
      let session_functions = triples(capability.module, "session_functions")
      let #(holders, held) = holders_of(modules, session_functions)
      let table =
        Table(
          names: capability_variant_names(capability.module),
          fields:,
          functions: triples(capability.module, "functions"),
          session_functions:,
          sessionless: sessionless(found),
          holders:,
          held:,
          context_holders: context_holders(found, holders),
          contexts:,
          callbacks: list.append(
            arguments(found, callback),
            instantiated(found, bound_callback),
          )
            |> list.unique,
          route_lists: arguments(found, route_list),
          routes:,
          sources: list.map(modules, fn(module) { module.source }),
        )
      case table.names, table.fields {
        [], _ | _, [] ->
          Error(
            capability_module
            <> " declares no Capability constructors or no fields",
          )
        _, _ -> Ok(table)
      }
    }
  }
}

fn triples(
  module: glance.Module,
  constant: String,
) -> List(#(String, String, String)) {
  list.flat_map(module.constants, fn(definition) {
    case definition.definition {
      glance.Constant(name:, value: glance.List(_, elements, _), ..)
        if name == constant
      -> list.filter_map(elements, triple_element)
      _ -> []
    }
  })
}

fn constructor(expression: glance.Expression) -> Result(String, Nil) {
  case expression {
    glance.Variable(_, name) -> Ok(name)
    glance.FieldAccess(_, glance.Variable(..), name) -> Ok(name)
    _ -> Error(Nil)
  }
}

/// The context types `fields` names, as `alias.Type`, resolved to the
/// module that defines each: an SDK module of that last segment, or a
/// module an SDK module imports under that alias. A context module outside
/// the SDK directory joins the SDK modules.
fn contexts_of(
  fields: List(#(String, String, String)),
  modules: List(Sdk),
  parse: fn(String) -> Result(Sdk, Nil),
) -> #(List(#(String, String, String)), List(Sdk)) {
  let named = list.map(fields, fn(field) { field.0 }) |> list.unique
  let #(found, updated_modules) =
    list.fold(named, #([], modules), fn(state, message) {
      resolve_context_entry(state, message, parse)
    })
  #(list.reverse(found), updated_modules)
}

fn resolve_context_entry(
  state: #(List(#(String, String, String)), List(Sdk)),
  message: String,
  parse: fn(String) -> Result(Sdk, Nil),
) -> #(List(#(String, String, String)), List(Sdk)) {
  let #(found, modules) = state
  case string.split_once(message, ".") {
    Error(Nil) -> state
    Ok(#(alias, name)) -> {
      let candidates = context_candidates(modules, alias)
      case find_defining_module(candidates, modules, name, parse) {
        Ok(module) -> #(
          [#(module.path, name, message), ..found],
          append_module_if_missing(modules, module),
        )
        Error(Nil) -> state
      }
    }
  }
}

fn context_candidates(modules: List(Sdk), alias: String) -> List(String) {
  list.append(
    list.filter_map(modules, fn(module) {
      case list.last(string.split(module.path, "/")) == Ok(alias) {
        True -> Ok(module.path)
        False -> Error(Nil)
      }
    }),
    list.filter_map(modules, fn(module) {
      dict.get(module.names.modules, alias)
    }),
  )
  |> list.unique
}

fn find_defining_module(
  candidates: List(String),
  modules: List(Sdk),
  name: String,
  parse: fn(String) -> Result(Sdk, Nil),
) -> Result(Sdk, Nil) {
  list.find_map(candidates, fn(path) {
    let module = case list.find(modules, fn(mod) { mod.path == path }) {
      Ok(module) -> Ok(module)
      Error(Nil) -> parse(path)
    }
    use module <- result.try(module)
    case defines(module.module, name) {
      True -> Ok(module)
      False -> Error(Nil)
    }
  })
}

fn append_module_if_missing(modules: List(Sdk), module: Sdk) -> List(Sdk) {
  use <- bool.guard(
    list.any(modules, fn(mod) { mod.path == module.path }),
    modules,
  )
  list.append(modules, [module])
}

fn capability_variant_names(module: glance.Module) -> List(String) {
  list.flat_map(module.custom_types, fn(definition) {
    case definition.definition.name {
      "Capability" ->
        list.map(definition.definition.variants, fn(variant) { variant.name })
      _ -> []
    }
  })
}

fn triple_element(
  element: glance.Expression,
) -> Result(#(String, String, String), Nil) {
  case element {
    glance.Tuple(
      _,
      [glance.String(_, first), glance.String(_, second), capability],
    ) ->
      constructor(capability)
      |> result.map(fn(capability) { #(first, second, capability) })
    _ -> Error(Nil)
  }
}

/// The project modules outside the SDK that define a type named in a
/// public SDK constructor's field or function's parameter.
fn referenced(modules: List(Sdk)) -> List(String) {
  list.flat_map(modules, fn(module) {
    list.append(
      list.flat_map(module.module.custom_types, public_variant_field_types),
      list.flat_map(module.module.functions, fn(definition) {
        case definition.definition.publicity {
          glance.Public ->
            list.filter_map(definition.definition.parameters, fn(parameter) {
              option.to_result(parameter.type_, Nil)
            })
          glance.Private -> []
        }
      }),
    )
    |> list.flat_map(named_modules(module, _))
  })
  |> list.unique
  |> list.filter(fn(path) {
    string.starts_with(path, "albedo/")
    && !list.any(modules, fn(module) { module.path == path })
  })
}

/// The modules of the named types inside a type written in `module`.
fn named_modules(module: Sdk, type_: glance.Type) -> List(String) {
  case type_ {
    glance.NamedType(name:, module: qualifier, parameters:, ..) -> [
      resolve_type(module, qualifier, name).0,
      ..list.flat_map(parameters, named_modules(module, _))
    ]
    glance.TupleType(elements:, ..) ->
      list.flat_map(elements, named_modules(module, _))
    glance.FunctionType(parameters:, return:, ..) ->
      list.flat_map([return, ..parameters], named_modules(module, _))
    glance.VariableType(..) | glance.HoleType(..) -> []
  }
}

/// The storage handle and the public SDK records with a field that holds
/// one, besides `contexts`, as contexts named `alias.Type`.
fn handle_holders(
  modules: List(Sdk),
  contexts: List(#(String, String, String)),
) -> List(#(String, String, String)) {
  list.flat_map(modules, fn(module) {
    let alias = list.last(string.split(module.path, "/")) |> result.unwrap("")
    list.filter_map(module.module.custom_types, fn(definition) {
      let custom = definition.definition
      let holds =
        #(module.path, custom.name) == handle
        || custom_holds_handle(module, custom)
      let known =
        list.any(contexts, fn(entry) {
          entry.0 == module.path && entry.1 == custom.name
        })
      case custom.publicity == glance.Public && holds && !known {
        True -> Ok(#(module.path, custom.name, alias <> "." <> custom.name))
        False -> Error(Nil)
      }
    })
  })
}

/// The SDK record types that hold a field `session_functions` names, in a
/// module that defines no public function of that name, and each such
/// field with its capability.
fn holders_of(
  modules: List(Sdk),
  session_functions: List(#(String, String, String)),
) -> #(List(#(String, String, String)), List(#(String, String, String))) {
  let found =
    list.flat_map(modules, fn(module) {
      let alias = list.last(string.split(module.path, "/")) |> result.unwrap("")
      let entries =
        list.filter(session_functions, fn(entry) {
          entry.0 == module.path
          && !list.any(module.module.functions, fn(definition) {
            definition.definition.name == entry.1
            && definition.definition.publicity == glance.Public
          })
        })
      list.flat_map(module.module.custom_types, fn(definition) {
        let custom = definition.definition
        let labels = variant_field_labels(custom)
        let message = alias <> "." <> custom.name
        list.filter_map(entries, fn(entry) {
          case
            custom.publicity == glance.Public && list.contains(labels, entry.1)
          {
            True ->
              Ok(#(
                #(module.path, custom.name, message),
                #(message, entry.1, entry.2),
              ))
            False -> Error(Nil)
          }
        })
      })
    })
  #(
    list.map(found, fn(pair) { pair.0 }) |> list.unique,
    list.map(found, fn(pair) { pair.1 }),
  )
}

/// The context fields whose type is one of `holders`.
fn context_holders(
  found: Found,
  holders: List(#(String, String, String)),
) -> List(#(String, String, String)) {
  list.flat_map(found.contexts, fn(entry) {
    let #(path, name, message) = entry
    list.flat_map(found.modules, fn(module) {
      case module.path == path {
        False -> []
        True -> context_holders_in_module(module, name, message, holders)
      }
    })
  })
}

/// The context types whose record has no `session` field.
fn sessionless(found: Found) -> List(String) {
  list.filter_map(found.contexts, fn(entry) {
    let #(path, name, message) = entry
    let has_session =
      list.any(found.modules, fn(module) {
        module.path == path && module_type_has_session(module.module, name)
      })
    case has_session {
      True -> Error(Nil)
      False -> Ok(message)
    }
  })
}

fn defines(module: glance.Module, name: String) -> Bool {
  list.any(module.custom_types, fn(definition) {
    definition.definition.name == name
  })
}

/// The SDK modules and context types, for resolving SDK types.
type Found {
  Found(modules: List(Sdk), contexts: List(#(String, String, String)))
}

/// A type as written in an SDK module, with the module it is written in.
type Written {
  Written(module: Sdk, type_: glance.Type)
}

/// The module and name a named type refers to from `module`.
fn resolve_type(
  module: Sdk,
  qualifier: Option(String),
  name: String,
) -> #(String, String) {
  case lookup(module.names, qualifier, name), qualifier {
    Ok(found), _ -> found
    Error(Nil), None -> #(module.path, name)
    Error(Nil), Some(alias) -> #(alias, name)
  }
}

/// `written` with a type alias the SDK defines replaced by its value,
/// repeatedly, at most `depth` times.
fn expand(found: Found, written: Written, depth: Int) -> Written {
  case written.type_, depth {
    glance.NamedType(name:, module: qualifier, ..), _ if depth > 0 -> {
      let #(path, name) = resolve_type(written.module, qualifier, name)
      let aliased = find_type_alias(found.modules, path, name)
      case aliased {
        Ok(aliased) -> expand(found, aliased, depth - 1)
        Error(Nil) -> written
      }
    }
    _, _ -> written
  }
}

/// The type parameters an instantiation binds, to the types written for
/// them where it is instantiated.
type Bindings =
  Dict(String, Written)

/// The context a type names, if it is one.
fn context(found: Found, written: Written) -> Option(String) {
  bound_context(found, written, dict.new())
}

/// `context`, with a type variable read through `bindings`.
fn bound_context(
  found: Found,
  written: Written,
  bindings: Bindings,
) -> Option(String) {
  case written.type_ {
    glance.VariableType(name:, ..) ->
      case dict.get(bindings, name) {
        Ok(bound) -> context(found, bound)
        Error(Nil) -> None
      }
    _ -> plain_context(found, written)
  }
}

fn plain_context(found: Found, written: Written) -> Option(String) {
  case expand(found, written, 8) {
    Written(module, glance.NamedType(name:, module: qualifier, ..)) -> {
      let #(path, name) = resolve_type(module, qualifier, name)
      list.find_map(found.contexts, fn(entry) {
        case entry.0 == path && entry.1 == name {
          True -> Ok(entry.2)
          False -> Error(Nil)
        }
      })
      |> option.from_result
    }
    _ -> None
  }
}

/// The context a function type's first parameter receives, also through
/// an `Option` of the function.
fn callback(found: Found, written: Written) -> Option(String) {
  bound_callback(found, written, dict.new())
}

/// `callback`, with a type variable read through `bindings`.
fn bound_callback(
  found: Found,
  written: Written,
  bindings: Bindings,
) -> Option(String) {
  case expand(found, written, 8) {
    Written(module, glance.FunctionType(parameters: [first, ..], ..)) ->
      bound_context(found, Written(module, first), bindings)
    Written(
      module,
      glance.NamedType(name:, module: qualifier, parameters: [inner], ..),
    ) ->
      case resolve_type(module, qualifier, name) == option_type {
        True -> bound_callback(found, Written(module, inner), bindings)
        False -> None
      }
    _ -> None
  }
}

/// The context a route tuple's handler receives.
fn route(found: Found, written: Written) -> Option(String) {
  case expand(found, written, 8) {
    Written(module, glance.TupleType(elements: [_, handler], ..)) ->
      callback(found, Written(module, handler))
    _ -> None
  }
}

/// The context the routes in a list type receive.
fn route_list(found: Found, written: Written) -> Option(String) {
  case expand(found, written, 8) {
    Written(
      module,
      glance.NamedType(name: "List", module: None, parameters: [inner], ..),
    ) -> route(found, Written(module, inner))
    _ -> None
  }
}

/// The SDK's public type aliases for one route.
fn route_aliases(found: Found) -> List(#(String, String, String)) {
  list.flat_map(found.modules, fn(module) {
    list.filter_map(module.module.type_aliases, fn(definition) {
      let alias = definition.definition
      case alias.publicity {
        glance.Public ->
          route(found, Written(module, alias.aliased))
          |> option.map(fn(context) { #(module.path, alias.name, context) })
          |> option.to_result(Nil)
        glance.Private -> Error(Nil)
      }
    })
  })
}

/// Every argument of a public SDK constructor or function whose type
/// `classify` gives a context: module, name, position, label, context.
fn arguments(
  found: Found,
  classify: fn(Found, Written) -> Option(String),
) -> List(#(String, String, Int, String, String)) {
  list.flat_map(found.modules, fn(module) {
    let entry = fn(name, position, label, type_) {
      classify(found, Written(module, type_))
      |> option.map(fn(context) {
        #(module.path, name, position, label, context)
      })
      |> option.to_result(Nil)
    }
    list.append(
      list.flat_map(module.module.custom_types, fn(definition) {
        public_constructor_arguments(definition.definition, entry)
      }),
      list.flat_map(module.module.functions, fn(definition) {
        public_function_arguments(definition.definition, entry)
      }),
    )
  })
}

/// A generic SDK custom type an argument type instantiates: the module that
/// defines it, the type, and its parameters bound to the types written for
/// them.
type Instance {
  Instance(module: Sdk, custom: glance.CustomType, bindings: Bindings)
}

/// Every instantiation of a generic SDK custom type in the type of a public
/// SDK constructor or function argument, at any depth.
fn instances(found: Found) -> List(Instance) {
  list.flat_map(found.modules, fn(module) {
    let types =
      list.append(
        list.flat_map(
          module.module.custom_types,
          public_non_opaque_variant_types,
        ),
        list.flat_map(module.module.functions, fn(definition) {
          let function = definition.definition
          case function.publicity {
            glance.Public ->
              list.filter_map(function.parameters, fn(parameter) {
                option.to_result(parameter.type_, Nil)
              })
            glance.Private -> []
          }
        }),
      )
    list.flat_map(types, fn(type_) {
      instances_in(found, Written(module, type_), 8)
    })
  })
}

fn instances_in(found: Found, written: Written, depth: Int) -> List(Instance) {
  let Written(module, type_) = written
  let deeper = fn(type_) {
    case depth > 0 {
      True -> instances_in(found, Written(module, type_), depth - 1)
      False -> []
    }
  }
  case type_ {
    glance.NamedType(name:, module: qualifier, parameters:, ..) -> {
      let #(path, name) = resolve_type(module, qualifier, name)
      let own =
        list.filter_map(found.modules, fn(defining) {
          use <- bool.guard(defining.path != path, Error(Nil))
          instantiate_generic(defining, module, name, parameters)
        })
      list.append(own, list.flat_map(parameters, deeper))
    }
    glance.TupleType(elements:, ..) -> list.flat_map(elements, deeper)
    glance.FunctionType(parameters:, return:, ..) ->
      list.flat_map([return, ..parameters], deeper)
    glance.VariableType(..) | glance.HoleType(..) -> []
  }
}

/// The fields of each instantiated generic SDK type's public constructors
/// whose bound type `classify` gives a context: module, constructor,
/// position, label, context, as `arguments` lays them out.
fn instantiated(
  found: Found,
  classify: fn(Found, Written, Bindings) -> Option(String),
) -> List(#(String, String, Int, String, String)) {
  list.flat_map(instances(found), fn(instance) {
    case instance.custom.publicity, instance.custom.opaque_ {
      glance.Public, False ->
        list.flat_map(instance.custom.variants, fn(variant) {
          instantiated_variant_fields(found, instance, variant, classify)
        })
      _, _ -> []
    }
  })
}

/// The public SDK constructor and function arguments whose type mentions a
/// context inside a function type, which `callbacks` and `route_lists` do
/// not cover: module, name, and position. A new argument shape the lint
/// cannot follow appears here, so its callbacks cannot escape the rule
/// unnoticed.
pub fn uncovered(
  files: List(#(String, String)),
  table: Table,
) -> List(#(String, String, Int)) {
  let modules =
    list.filter_map(table.sources, fn(path) {
      use text <- result.try(list.key_find(files, path))
      use module <- result.map(glance.module(text) |> result.replace_error(Nil))
      Sdk(path, module_path(path), names(module), module)
    })
  let found = Found(modules:, contexts: table.contexts)
  let covered =
    list.append(table.callbacks, table.route_lists)
    |> list.map(fn(entry) { #(entry.0, entry.1, entry.2) })
    |> set.from_list
  let mentioned = fn(found, written, bindings) {
    case mentions(found, written, bindings, False, 8) {
      True -> Some("")
      False -> None
    }
  }
  list.append(
    arguments(found, fn(found, written) {
      mentioned(found, written, dict.new())
    }),
    instantiated(found, mentioned),
  )
  |> list.map(fn(entry) { #(entry.0, entry.1, entry.2) })
  |> list.unique
  |> list.filter(fn(entry) { !set.contains(covered, entry) })
}

/// Whether a type names a context in a function type's parameters,
/// anywhere inside it, reading a type variable through `bindings`.
fn mentions(
  found: Found,
  written: Written,
  bindings: Bindings,
  inside: Bool,
  depth: Int,
) -> Bool {
  let Written(module, type_) = expand(found, written, 8)
  let deeper = fn(type_, inside) {
    depth > 0
    && mentions(found, Written(module, type_), bindings, inside, depth - 1)
  }
  case type_ {
    glance.NamedType(parameters:, ..) ->
      mentions_named(found, module, type_, parameters, inside, deeper)
    glance.TupleType(elements:, ..) -> list.any(elements, deeper(_, inside))
    glance.FunctionType(parameters:, return:, ..) ->
      list.any(parameters, deeper(_, True)) || deeper(return, inside)
    glance.VariableType(name:, ..) ->
      mentions_variable(found, bindings, name, inside, depth)
    glance.HoleType(..) -> False
  }
}

fn mentions_named(
  found: Found,
  module: Sdk,
  type_: glance.Type,
  parameters: List(glance.Type),
  inside: Bool,
  deeper: fn(glance.Type, Bool) -> Bool,
) -> Bool {
  { inside && context(found, Written(module, type_)) != None }
  || list.any(parameters, deeper(_, inside))
}

fn mentions_variable(
  found: Found,
  bindings: Bindings,
  name: String,
  inside: Bool,
  depth: Int,
) -> Bool {
  case dict.get(bindings, name) {
    Ok(bound) ->
      depth > 0 && mentions(found, bound, dict.new(), inside, depth - 1)
    Error(Nil) -> False
  }
}

fn public_variant_field_types(
  definition: glance.Definition(glance.CustomType),
) -> List(glance.Type) {
  let custom = definition.definition
  case custom.publicity {
    glance.Public ->
      list.flat_map(custom.variants, fn(variant) {
        list.map(variant.fields, fn(field) { field.item })
      })
    glance.Private -> []
  }
}

fn custom_holds_handle(module: Sdk, custom: glance.CustomType) -> Bool {
  list.any(custom.variants, fn(variant) {
    list.any(variant.fields, fn(field) {
      case field.item {
        glance.NamedType(name:, module: qualifier, ..) ->
          resolve_type(module, qualifier, name) == handle
        _ -> False
      }
    })
  })
}

fn variant_field_labels(custom: glance.CustomType) -> List(String) {
  list.flat_map(custom.variants, fn(variant) {
    list.filter_map(variant.fields, fn(field) {
      case field {
        glance.LabelledVariantField(label:, ..) -> Ok(label)
        glance.UnlabelledVariantField(..) -> Error(Nil)
      }
    })
  })
}

fn context_holders_in_module(
  module: Sdk,
  name: String,
  message: String,
  holders: List(#(String, String, String)),
) -> List(#(String, String, String)) {
  list.flat_map(module.module.custom_types, fn(definition) {
    case definition.definition.name == name {
      False -> []
      True ->
        list.flat_map(definition.definition.variants, fn(variant) {
          list.filter_map(variant.fields, fn(field) {
            held_field_entry(module, message, holders, field)
          })
        })
    }
  })
}

fn held_field_entry(
  module: Sdk,
  message: String,
  holders: List(#(String, String, String)),
  field: glance.VariantField,
) -> Result(#(String, String, String), Nil) {
  case field {
    glance.LabelledVariantField(
      label:,
      item: glance.NamedType(name: held, module: qualifier, ..),
    ) -> {
      let #(held_path, held) = resolve_type(module, qualifier, held)
      list.find_map(holders, fn(holder) {
        case holder.0 == held_path && holder.1 == held {
          True -> Ok(#(message, label, holder.2))
          False -> Error(Nil)
        }
      })
    }
    _ -> Error(Nil)
  }
}

fn module_type_has_session(module: glance.Module, name: String) -> Bool {
  list.any(module.custom_types, fn(definition) {
    definition.definition.name == name
    && list.any(definition.definition.variants, fn(variant) {
      list.any(variant.fields, fn(field) {
        case field {
          glance.LabelledVariantField(label: "session", ..) -> True
          _ -> False
        }
      })
    })
  })
}

fn find_type_alias(
  modules: List(Sdk),
  path: String,
  name: String,
) -> Result(Written, Nil) {
  list.find_map(modules, fn(module) {
    use <- bool.guard(module.path != path, Error(Nil))
    list.find_map(module.module.type_aliases, fn(definition) {
      case definition.definition.name == name {
        True -> Ok(Written(module, definition.definition.aliased))
        False -> Error(Nil)
      }
    })
  })
}

fn public_constructor_arguments(
  custom: glance.CustomType,
  entry: fn(String, Int, String, glance.Type) ->
    Result(#(String, String, Int, String, String), Nil),
) -> List(#(String, String, Int, String, String)) {
  case custom.publicity, custom.opaque_ {
    glance.Public, False ->
      list.flat_map(custom.variants, fn(variant) {
        list.index_map(variant.fields, fn(field, position) {
          case field {
            glance.LabelledVariantField(item:, label:) ->
              entry(variant.name, position, label, item)
            glance.UnlabelledVariantField(item:) ->
              entry(variant.name, position, "", item)
          }
        })
        |> result.values
      })
    _, _ -> []
  }
}

fn public_function_arguments(
  function: glance.Function,
  entry: fn(String, Int, String, glance.Type) ->
    Result(#(String, String, Int, String, String), Nil),
) -> List(#(String, String, Int, String, String)) {
  case function.publicity {
    glance.Public ->
      list.index_map(function.parameters, fn(parameter, position) {
        case parameter.type_ {
          Some(type_) ->
            entry(
              function.name,
              position,
              option.unwrap(parameter.label, ""),
              type_,
            )
          None -> Error(Nil)
        }
      })
      |> result.values
    glance.Private -> []
  }
}

fn public_non_opaque_variant_types(
  definition: glance.Definition(glance.CustomType),
) -> List(glance.Type) {
  let custom = definition.definition
  case custom.publicity, custom.opaque_ {
    glance.Public, False ->
      list.flat_map(custom.variants, fn(variant) {
        list.map(variant.fields, fn(field) { field.item })
      })
    _, _ -> []
  }
}

fn instantiate_generic(
  defining: Sdk,
  module: Sdk,
  name: String,
  parameters: List(glance.Type),
) -> Result(Instance, Nil) {
  list.find_map(defining.module.custom_types, fn(definition) {
    let custom = definition.definition
    case
      custom.name == name
      && custom.parameters != []
      && list.length(custom.parameters) == list.length(parameters)
    {
      True ->
        Ok(Instance(
          defining,
          custom,
          list.zip(custom.parameters, list.map(parameters, Written(module, _)))
            |> dict.from_list,
        ))
      False -> Error(Nil)
    }
  })
}

fn instantiated_variant_fields(
  found: Found,
  instance: Instance,
  variant: glance.Variant,
  classify: fn(Found, Written, Bindings) -> Option(String),
) -> List(#(String, String, Int, String, String)) {
  list.index_map(variant.fields, fn(field, position) {
    let label = case field {
      glance.LabelledVariantField(label:, ..) -> label
      glance.UnlabelledVariantField(..) -> ""
    }
    classify(found, Written(instance.module, field.item), instance.bindings)
    |> option.map(fn(context) {
      #(instance.module.path, variant.name, position, label, context)
    })
    |> option.to_result(Nil)
  })
  |> result.values
}
