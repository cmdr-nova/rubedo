//// Which extension a capability read runs under (robot-docs/extensions.md,
//// "Extension capabilities"). The host gates each `extension.Extension`
//// value by its own `uses`, so a read must be declared by every extension
//// whose plugins can run it.
////
//// A module's functions and constants form a call graph: an edge for every
//// reference to another of them, called or passed as a value. A constructor
//// is rooted at the function that writes it, and a public definition that
//// another module in the extension's directory references is a root of its
//// own, since code there may run under any extension of the directory. A
//// function reachable from one constructor's root and no other root runs
//// only under that extension. Every other read, including every read in a
//// module that builds no extension, is shared by the directory's
//// extensions.
////
//// Code that moves plugins between `Extension` values runs under a value
//// whose `uses` the call graph cannot follow: a record update of an
//// `Extension`, an `Extension` pattern, or a `.plugins` or `.initialise`
//// field access. Every read in a directory with one is shared.
////
//// A definition another extension directory references may run under any
//// extension that installs it, whatever this directory declares, so a read
//// in code reachable from one is a finding of its own (`Outside`).
////
//// Names a local binding shadows still count as edges. An extra edge only
//// makes a function reachable from more roots, which shares its reads, so
//// the graph over-approximates which extensions run a function and never
//// misses one.

import albedo_lint/capabilities.{type Read}
import albedo_lint/capability_table.{type Names, type Table}
import glance
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// The module that defines `extension.Extension`.
const sdk = "albedo/harness/sdk/extension"

/// The module that defines `capability.Capability`.
const capability = "albedo/harness/sdk/capability"

/// What a constructor passes as `uses`.
pub type Uses {
  /// `uses: []`.
  NoUses
  /// A reference to a constant: the module that defines it and its name.
  Constant(module: String, name: String)
  /// Any other expression, which the lint cannot read.
  Unchecked
}

/// An `extension.Extension(...)` call.
pub type Constructor {
  Constructor(
    /// Unique among the checkout's constructors.
    id: String,
    /// The extension's name, or where it is built when the name is not a
    /// literal.
    name: String,
    /// The function the call is written in.
    function: String,
    uses: Uses,
    /// Where the `uses` argument is written.
    location: glance.Span,
  )
}

/// Which extensions a read runs under.
pub type Owner {
  /// Only the extension with this constructor id.
  Only(String)
  /// Any extension in the directory.
  Shared
  /// Code another extension directory reaches, which runs under whichever
  /// extension installs it.
  Outside
}

/// The module path of a source path, `src/a/b.gleam` to `a/b`.
pub fn module_path(path: String) -> String {
  let path = case string.starts_with(path, "src/") {
    True -> string.drop_start(path, 4)
    False -> path
  }
  case string.ends_with(path, ".gleam") {
    True -> string.drop_end(path, 6)
    False -> path
  }
}

/// Every `extension.Extension(...)` call in `module`, which lives at module
/// path `path`.
pub fn constructors(module: glance.Module, path: String) -> List(Constructor) {
  let names = capability_table.names(module)
  list.flat_map(module.functions, fn(definition) {
    let function = definition.definition
    let local = locally_bound(function)
    body_expressions(function.body)
    |> list.filter_map(fn(expression) {
      case expression {
        glance.Call(location, callee, arguments) ->
          case is_sdk(names, callee, "Extension") {
            True ->
              Ok(constructor(
                names,
                path,
                function.name,
                local,
                location,
                arguments,
              ))
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  })
}

/// Every name a function binds locally: its parameters and every pattern,
/// anonymous function parameter, `let`, and `use` in its body. A bare name
/// one of them binds anywhere in the function may not be the module's.
fn locally_bound(function: glance.Function) -> Set(String) {
  let names = fn(parameters: List(glance.AssignmentName)) {
    list.filter_map(parameters, fn(name) {
      case name {
        glance.Named(name) -> Ok(name)
        glance.Discarded(_) -> Error(Nil)
      }
    })
  }
  let nested =
    body_expressions(function.body)
    |> list.flat_map(fn(expression) {
      case expression {
        glance.Block(_, body) -> statement_bindings(body)
        glance.Fn(arguments:, body:, ..) ->
          list.append(
            names(list.map(arguments, fn(argument) { argument.name })),
            statement_bindings(body),
          )
        glance.Case(_, _, clauses) ->
          list.flat_map(clauses, fn(clause) {
            list.flat_map(list.flatten(clause.patterns), capabilities.bound)
          })
        _ -> []
      }
    })
  list.flatten([
    names(list.map(function.parameters, fn(parameter) { parameter.name })),
    statement_bindings(function.body),
    nested,
  ])
  |> set.from_list
}

fn statement_bindings(body: List(glance.Statement)) -> List(String) {
  list.flat_map(body, fn(statement) {
    case statement {
      glance.Assignment(pattern:, ..) -> capabilities.bound(pattern)
      glance.Use(patterns:, ..) ->
        list.flat_map(patterns, fn(item) { capabilities.bound(item.pattern) })
      _ -> []
    }
  })
}

fn constructor(
  names: Names,
  path: String,
  function: String,
  local: Set(String),
  location: glance.Span,
  arguments: List(glance.Field(glance.Expression)),
) -> Constructor {
  let name =
    argument(arguments, 0, "name")
    |> result.try(fn(item) {
      case item {
        glance.String(_, name) -> Ok(name)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap(short(path) <> "." <> function)
  let #(uses, at) = case shorthand(arguments, "uses") {
    Ok(at) -> #(uses_of(names, path, local, glance.Variable(at, "uses")), at)
    Error(Nil) ->
      case argument(arguments, 7, "uses") {
        Ok(item) -> #(uses_of(names, path, local, item), item.location)
        Error(Nil) -> #(Unchecked, location)
      }
  }
  Constructor(
    id: path <> ":" <> int.to_string(location.start),
    name:,
    function:,
    uses:,
    location: at,
  )
}

fn short(path: String) -> String {
  case list.reverse(string.split(path, "/")) {
    [file, directory, ..] -> directory <> "/" <> file
    _ -> path
  }
}

/// The argument at `position`, or labelled `label`.
fn argument(
  arguments: List(glance.Field(glance.Expression)),
  position: Int,
  label: String,
) -> Result(glance.Expression, Nil) {
  let labelled =
    list.find_map(arguments, fn(field) {
      case field {
        glance.LabelledField(label: found, item:, ..) if found == label ->
          Ok(item)
        _ -> Error(Nil)
      }
    })
  use <- result.lazy_or(labelled)
  list.index_map(arguments, fn(field, index) { #(field, index) })
  |> list.find_map(fn(entry) {
    case entry {
      #(glance.UnlabelledField(item), index) if index == position -> Ok(item)
      _ -> Error(Nil)
    }
  })
}

fn shorthand(
  arguments: List(glance.Field(glance.Expression)),
  label: String,
) -> Result(glance.Span, Nil) {
  list.find_map(arguments, fn(field) {
    case field {
      glance.ShorthandField(label: found, location:) if found == label ->
        Ok(location)
      _ -> Error(Nil)
    }
  })
}

/// What a `uses:` argument names. A bare name the function binds locally
/// is not the module's constant, whatever it holds.
fn uses_of(
  names: Names,
  path: String,
  local: Set(String),
  item: glance.Expression,
) -> Uses {
  case item {
    glance.List(_, [], None) -> NoUses
    glance.Variable(_, name) ->
      case
        set.contains(local, name),
        capability_table.lookup(names, None, name)
      {
        True, _ -> Unchecked
        False, Ok(#(module, name)) -> Constant(module, name)
        False, Error(Nil) -> Constant(path, name)
      }
    glance.FieldAccess(_, glance.Variable(_, alias), name) ->
      case capability_table.lookup(names, Some(alias), name) {
        Ok(#(module, name)) -> Constant(module, name)
        Error(Nil) -> Unchecked
      }
    _ -> Unchecked
  }
}

/// Where `module` updates an `extension.Extension` record's `uses`. A
/// record update keeps its record's declaration, so only a constructor may
/// set one.
pub fn updated_uses(module: glance.Module) -> List(glance.Span) {
  let names = capability_table.names(module)
  list.flat_map(module.functions, fn(definition) {
    body_expressions(definition.definition.body)
    |> list.filter_map(fn(expression) {
      case expression {
        glance.RecordUpdate(
          location:,
          module: qualifier,
          constructor:,
          fields:,
          ..,
        ) ->
          case
            capability_table.lookup(names, qualifier, constructor)
            == Ok(#(sdk, "Extension"))
            && list.any(fields, fn(field) { field.label == "uses" })
          {
            True -> Ok(location)
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  })
}

fn is_sdk(names: Names, callee: glance.Expression, name: String) -> Bool {
  let found = case callee {
    glance.Variable(_, local) -> capability_table.lookup(names, None, local)
    glance.FieldAccess(_, glance.Variable(_, alias), local) ->
      capability_table.lookup(names, Some(alias), local)
    _ -> Error(Nil)
  }
  found == Ok(#(sdk, name))
}

/// `module`'s constants whose value is a list of capability constructors,
/// written qualified or imported unqualified: each name and its elements,
/// with where each is written.
pub fn capability_constants(
  module: glance.Module,
) -> List(#(String, List(#(String, glance.Span)))) {
  let names = capability_table.names(module)
  list.filter_map(module.constants, fn(definition) {
    case definition.definition {
      glance.Constant(name:, value: glance.List(_, elements, None), ..) -> {
        let found =
          list.try_map(elements, fn(element) {
            let reference = case element {
              glance.Variable(location, local) -> Ok(#(None, local, location))
              glance.FieldAccess(location, glance.Variable(_, alias), local) ->
                Ok(#(Some(alias), local, location))
              _ -> Error(Nil)
            }
            use #(qualifier, local, location) <- result.try(reference)
            case capability_table.lookup(names, qualifier, local) {
              Ok(#(module, found)) if module == capability ->
                Ok(#(found, location))
              _ -> Error(Nil)
            }
          })
        result.map(found, fn(elements) { #(name, elements) })
      }
      _ -> Error(Nil)
    }
  })
}

/// Whether `module` moves code between `Extension` values: a record update
/// of an `Extension`, an `Extension` pattern, or a `.plugins` or
/// `.initialise` field access. The moved plugins run under a value whose
/// `uses` the call graph cannot follow.
pub fn moves_plugins(module: glance.Module) -> Bool {
  plugin_moves(module) != []
}

/// Where `module` moves code between `Extension` values.
pub fn plugin_moves(module: glance.Module) -> List(glance.Span) {
  let names = capability_table.names(module)
  let extension = fn(qualifier, constructor) {
    capability_table.lookup(names, qualifier, constructor)
    == Ok(#(sdk, "Extension"))
  }
  list.append(
    list.filter_map(module_expressions(module), fn(expression) {
      case expression {
        glance.FieldAccess(location, _, "plugins")
        | glance.FieldAccess(location, _, "initialise") -> Ok(location)
        glance.RecordUpdate(location:, module: qualifier, constructor:, ..) ->
          case extension(qualifier, constructor) {
            True -> Ok(location)
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }),
    list.flat_map(module_patterns(module), variants(_, extension)),
  )
}

/// Where a pattern, or one inside it, is a variant `named` accepts.
fn variants(
  pattern: glance.Pattern,
  named: fn(Option(String), String) -> Bool,
) -> List(glance.Span) {
  let inner = variants(_, named)
  case pattern {
    glance.PatternVariant(location:, module:, constructor:, arguments:, ..) -> {
      let own = case named(module, constructor) {
        True -> [location]
        False -> []
      }
      list.append(
        own,
        list.flat_map(arguments, fn(argument) {
          case argument {
            glance.LabelledField(item:, ..) -> inner(item)
            glance.UnlabelledField(item) -> inner(item)
            glance.ShorthandField(..) -> []
          }
        }),
      )
    }
    glance.PatternTuple(_, elements) -> list.flat_map(elements, inner)
    glance.PatternList(_, elements, tail) ->
      list.append(
        list.flat_map(elements, inner),
        option.map(tail, inner) |> option.unwrap([]),
      )
    glance.PatternAssignment(_, pattern, _) -> inner(pattern)
    _ -> []
  }
}

/// Every pattern in `module`'s functions.
fn module_patterns(module: glance.Module) -> List(glance.Pattern) {
  let statements = fn(body: List(glance.Statement)) {
    list.flat_map(body, fn(statement) {
      case statement {
        glance.Assignment(pattern:, ..) -> [pattern]
        glance.Use(patterns:, ..) ->
          list.map(patterns, fn(item) { item.pattern })
        _ -> []
      }
    })
  }
  list.flat_map(module.functions, fn(definition) {
    let body = definition.definition.body
    list.append(
      statements(body),
      list.flat_map(body_expressions(body), fn(expression) {
        case expression {
          glance.Block(_, body) -> statements(body)
          glance.Fn(body:, ..) -> statements(body)
          glance.Case(_, _, clauses) ->
            list.flat_map(clauses, fn(clause) { list.flatten(clause.patterns) })
          _ -> []
        }
      }),
    )
  })
}

/// Each of `module`'s functions and constants, with the definitions of
/// other modules it refers to, qualified or imported unqualified: module
/// path and name.
pub fn definition_references(
  module: glance.Module,
) -> List(#(String, List(#(String, String)))) {
  let names = capability_table.names(module)
  let found = fn(expressions: List(glance.Expression)) {
    list.flat_map(expressions, fn(expression) {
      case expression {
        glance.FieldAccess(_, glance.Variable(_, alias), name) ->
          case dict.get(names.modules, alias) {
            Ok(path) -> [#(path, name)]
            Error(Nil) -> []
          }
        _ ->
          local_references(expression)
          |> list.filter_map(dict.get(names.unqualified, _))
      }
    })
    |> list.unique
  }
  list.append(
    list.map(module.functions, fn(definition) {
      let function = definition.definition
      #(function.name, found(body_expressions(function.body)))
    }),
    list.map(module.constants, fn(definition) {
      let constant = definition.definition
      #(constant.name, found(expressions(constant.value)))
    }),
  )
}

/// Each capability read in `module`, with the extensions it runs under.
/// `constructors` are the module's own, `external` names the module's
/// definitions another module of the directory references, `outside` the
/// definitions another extension directory reaches, and `moved` says the
/// directory moves plugins between `Extension` values.
pub fn attributed(
  module: glance.Module,
  table: Table,
  constructors: List(Constructor),
  external: List(String),
  outside: List(String),
  moved: Bool,
) -> List(#(Owner, Read)) {
  let graph = call_graph(module)
  let roots =
    list.append(
      list.map(constructors, fn(constructor) {
        #(Some(constructor.id), constructor.function)
      }),
      list.map(external, fn(name) { #(None, name) }),
    )
  let reached =
    list.map(roots, fn(root) { #(root.0, reach(graph, [root.1], set.new())) })
  capabilities.function_reads_in(module, table)
  |> list.flat_map(fn(entry) {
    let #(function, reads) = entry
    let owners =
      list.filter_map(reached, fn(root) {
        case set.contains(root.1, function) {
          True -> Ok(root.0)
          False -> Error(Nil)
        }
      })
      |> list.unique
    let owner = case list.contains(outside, function), moved, owners {
      True, _, _ -> Outside
      False, False, [Some(id)] -> Only(id)
      False, _, _ -> Shared
    }
    list.map(reads, fn(read) { #(owner, read) })
  })
}

/// Each function and constant to the module's functions and constants it
/// refers to.
pub fn call_graph(module: glance.Module) -> Dict(String, List(String)) {
  let defined =
    list.append(
      list.map(module.functions, fn(definition) { definition.definition.name }),
      list.map(module.constants, fn(definition) { definition.definition.name }),
    )
    |> set.from_list
  let edges = fn(expressions: List(glance.Expression)) {
    list.flat_map(expressions, local_references)
    |> list.filter(set.contains(defined, _))
    |> list.unique
  }
  list.append(
    list.map(module.functions, fn(definition) {
      let function = definition.definition
      #(function.name, edges(body_expressions(function.body)))
    }),
    list.map(module.constants, fn(definition) {
      let constant = definition.definition
      #(constant.name, edges(expressions(constant.value)))
    }),
  )
  |> dict.from_list
}

fn reach(
  graph: Dict(String, List(String)),
  pending: List(String),
  seen: Set(String),
) -> Set(String) {
  case pending {
    [] -> seen
    [name, ..rest] ->
      case set.contains(seen, name) {
        True -> reach(graph, rest, seen)
        False ->
          reach(
            graph,
            list.append(dict.get(graph, name) |> result.unwrap([]), rest),
            set.insert(seen, name),
          )
      }
  }
}

/// The unqualified names an expression itself refers to: a variable, or a
/// shorthand argument or record field, which names a variable of its label.
fn local_references(expression: glance.Expression) -> List(String) {
  let shorthands = fn(fields: List(glance.Field(glance.Expression))) {
    list.filter_map(fields, fn(field) {
      case field {
        glance.ShorthandField(label:, ..) -> Ok(label)
        _ -> Error(Nil)
      }
    })
  }
  case expression {
    glance.Variable(_, name) -> [name]
    glance.Call(_, _, arguments) -> shorthands(arguments)
    glance.FnCapture(_, _, _, before, after) ->
      shorthands(list.append(before, after))
    glance.RecordUpdate(fields:, ..) ->
      list.filter_map(fields, fn(field) {
        case field.item {
          None -> Ok(field.label)
          Some(_) -> Error(Nil)
        }
      })
    _ -> []
  }
}

fn module_expressions(module: glance.Module) -> List(glance.Expression) {
  list.append(
    list.flat_map(module.functions, fn(definition) {
      body_expressions(definition.definition.body)
    }),
    list.flat_map(module.constants, fn(definition) {
      expressions(definition.definition.value)
    }),
  )
}

fn body_expressions(body: List(glance.Statement)) -> List(glance.Expression) {
  list.flat_map(body, fn(statement) {
    case statement {
      glance.Expression(expression) -> expressions(expression)
      glance.Assert(_, expression, message) ->
        list.append(expressions(expression), optional(message))
      glance.Assignment(kind:, value:, ..) ->
        list.append(expressions(value), case kind {
          glance.LetAssert(message) -> optional(message)
          glance.Let -> []
        })
      glance.Use(function:, ..) -> expressions(function)
    }
  })
}

fn optional(expression: Option(glance.Expression)) -> List(glance.Expression) {
  case expression {
    Some(expression) -> expressions(expression)
    None -> []
  }
}

fn field_expressions(
  fields: List(glance.Field(glance.Expression)),
) -> List(glance.Expression) {
  list.flat_map(fields, fn(field) {
    case field {
      glance.LabelledField(item:, ..) -> expressions(item)
      glance.UnlabelledField(item) -> expressions(item)
      glance.ShorthandField(..) -> []
    }
  })
}

/// `expression` and every expression inside it.
fn expressions(expression: glance.Expression) -> List(glance.Expression) {
  let inner = case expression {
    glance.Int(..)
    | glance.Float(..)
    | glance.String(..)
    | glance.Variable(..) -> []
    glance.NegateInt(_, value) -> expressions(value)
    glance.NegateBool(_, value) -> expressions(value)
    glance.Block(_, body) -> body_expressions(body)
    glance.Panic(_, message) -> optional(message)
    glance.Todo(_, message) -> optional(message)
    glance.Tuple(_, elements) -> list.flat_map(elements, expressions)
    glance.List(_, elements, rest) ->
      list.append(list.flat_map(elements, expressions), optional(rest))
    glance.Fn(body:, ..) -> body_expressions(body)
    glance.RecordUpdate(record:, fields:, ..) ->
      list.append(
        expressions(record),
        list.flat_map(fields, fn(field) { optional(field.item) }),
      )
    glance.FieldAccess(_, container, _) -> expressions(container)
    glance.Call(_, function, arguments) ->
      list.append(expressions(function), field_expressions(arguments))
    glance.TupleIndex(_, tuple, _) -> expressions(tuple)
    glance.FnCapture(_, _, function, before, after) ->
      list.append(
        expressions(function),
        field_expressions(list.append(before, after)),
      )
    glance.BitString(_, segments) ->
      list.flat_map(segments, fn(segment) {
        list.append(
          expressions(segment.0),
          list.flat_map(segment.1, fn(option) {
            case option {
              glance.SizeValueOption(size) -> expressions(size)
              _ -> []
            }
          }),
        )
      })
    glance.Case(_, subjects, clauses) ->
      list.append(
        list.flat_map(subjects, expressions),
        list.flat_map(clauses, fn(clause) {
          list.append(optional(clause.guard), expressions(clause.body))
        }),
      )
    glance.BinaryOperator(_, _, left, right) ->
      list.append(expressions(left), expressions(right))
    glance.Echo(_, value, message) ->
      list.append(optional(value), optional(message))
  }
  [expression, ..inner]
}
