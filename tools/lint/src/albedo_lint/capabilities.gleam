//// Which host capabilities a module reads from the contexts the host hands
//// extensions (robot-docs/extensions.md, "Extension capabilities"). A read
//// is a field access on a variable whose type is a known context, or a
//// record pattern of a context that binds a capability field.
////
//// Gleam's types are not available to a lint, so a variable's context type
//// comes from what the source says: a parameter or `let` annotation, an
//// alias of a known variable, or the callback position of an anonymous
//// function the SDK calls with a context, such as a `StartupPlugin`'s
//// callback or a host route's handler. A context passed to a helper reaches
//// the helper's annotated parameter, so the helper's reads count as well.
////
//// The mapping from field to capability follows `sdk/capability`. Change
//// both, and the host gate in `sdk/extension`, together.

import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A capability field read, with the context type it was read from.
pub type Read {
  Read(
    capability: String,
    field: String,
    context: String,
    location: glance.Span,
  )
}

/// Each capability's constructor name in `sdk/capability`.
pub const names = [
  "Inbox", "Mail", "SessionControl", "SessionState", "Sessions", "Remote",
  "Intake", "ShellOutput", "Upstream", "Models", "Providers", "Invalidate",
  "EditorOverlay",
]

/// The context types: the module that defines each, the type's name (also
/// its constructor's), and the name used in messages.
const contexts = [
  #("albedo/harness/sdk/host", "Context", "host.Context"),
  #("albedo/harness/sdk/extension", "Daemon", "extension.Daemon"),
  #("albedo/harness/sdk/extension", "Preparation", "extension.Preparation"),
  #("albedo/harness/sdk/extension", "Startup", "extension.Startup"),
  #("albedo/harness/sdk/extension", "Setup", "extension.Setup"),
  #("albedo/transfer", "BindingsContext", "transfer.BindingsContext"),
]

/// The capability each gated field of each context carries. Every other
/// field is plain data the host always passes.
const fields = [
  #("host.Context", "inbox", "Inbox"),
  #("host.Context", "letters", "Mail"),
  #("host.Context", "send_mail", "Mail"),
  #("host.Context", "control", "SessionControl"),
  #("host.Context", "session_state", "SessionState"),
  #("host.Context", "correspondents", "Remote"),
  #("host.Context", "ask_moved", "Remote"),
  #("host.Context", "read_shell_output", "ShellOutput"),
  #("host.Context", "searches", "Providers"),
  #("host.Context", "worktrees", "Providers"),
  #("host.Context", "imagegens", "Providers"),
  #("host.Context", "followers", "Providers"),
  #("extension.Daemon", "inbox", "Inbox"),
  #("extension.Daemon", "upstream", "Upstream"),
  #("extension.Daemon", "models", "Models"),
  #("extension.Daemon", "efforts", "Models"),
  #("extension.Daemon", "sessions", "Sessions"),
  #("extension.Daemon", "searches", "Providers"),
  #("extension.Daemon", "invalidate", "Invalidate"),
  #("extension.Daemon", "tell_refused", "Remote"),
  #("extension.Daemon", "hook_gone", "Remote"),
  #("extension.Daemon", "session_state", "SessionState"),
  #("extension.Daemon", "control", "SessionControl"),
  #("extension.Daemon", "intake_port", "Intake"),
  #("extension.Preparation", "letters", "Mail"),
  #("extension.Preparation", "editor_overlay", "EditorOverlay"),
  #("extension.Preparation", "intake_port", "Intake"),
  #("extension.Startup", "inbox", "Inbox"),
  #("extension.Startup", "invalidate", "Invalidate"),
  #("extension.Setup", "inbox", "Inbox"),
  #("transfer.BindingsContext", "intake_url", "Intake"),
]

/// Anonymous functions the SDK calls with a context: the module and name of
/// the constructor or function they are passed to, the argument's position
/// and label, and the context its first parameter receives.
const callbacks = [
  #("albedo/harness/sdk/extension", "Service", 1, "handle", "extension.Daemon"),
  #("albedo/harness/sdk/service", "json", 1, "handle", "extension.Daemon"),
  #(
    "albedo/harness/sdk/extension",
    "StartupPlugin",
    0,
    "start",
    "extension.Startup",
  ),
  #(
    "albedo/harness/sdk/extension",
    "OwnedManagedPlugin",
    0,
    "prepare",
    "extension.Preparation",
  ),
  #(
    "albedo/harness/sdk/extension",
    "StartedOwnedManaged",
    0,
    "prepare",
    "extension.Preparation",
  ),
  #(
    "albedo/harness/sdk/extension",
    "Extension",
    4,
    "initialise",
    "extension.Setup",
  ),
  #("albedo/transfer", "Adapter", -1, "bindings", "transfer.BindingsContext"),
]

/// What a module's names refer to.
type Scope {
  Scope(
    /// Module aliases to module paths.
    modules: Dict(String, String),
    /// Unqualified type and value imports to their module and name.
    unqualified: Dict(String, #(String, String)),
  )
}

/// Variables known to hold a context, to the context's message name.
type Env =
  Dict(String, String)

/// Every capability read in `module`.
pub fn reads(module: glance.Module) -> List(Read) {
  let scope = scope_of(module)
  list.flat_map(module.functions, fn(definition) {
    let function = definition.definition
    let env =
      list.fold(function.parameters, dict.new(), fn(env, parameter) {
        bind_name(env, parameter.name, annotated(scope, parameter.type_))
      })
    statements(scope, env, function.body)
  })
}

/// The capability a context's field carries, if it is gated.
pub fn capability_of(context: String, field: String) -> Result(String, Nil) {
  list.find_map(fields, fn(entry) {
    case entry.0 == context && entry.1 == field {
      True -> Ok(entry.2)
      False -> Error(Nil)
    }
  })
}

fn scope_of(module: glance.Module) -> Scope {
  list.fold(module.imports, Scope(dict.new(), dict.new()), fn(scope, item) {
    let imported = item.definition
    let alias = case imported.alias {
      Some(glance.Named(alias)) -> Ok(alias)
      Some(glance.Discarded(_)) -> Error(Nil)
      None ->
        string.split(imported.module, "/")
        |> list.last
    }
    let modules = case alias {
      Ok(alias) -> dict.insert(scope.modules, alias, imported.module)
      Error(Nil) -> scope.modules
    }
    let unqualified =
      list.fold(
        list.append(imported.unqualified_types, imported.unqualified_values),
        scope.unqualified,
        fn(unqualified, name) {
          dict.insert(unqualified, option.unwrap(name.alias, name.name), #(
            imported.module,
            name.name,
          ))
        },
      )
    Scope(modules:, unqualified:)
  })
}

/// The module and name a possibly qualified reference resolves to.
fn resolve(
  scope: Scope,
  qualifier: Option(String),
  name: String,
) -> Result(#(String, String), Nil) {
  case qualifier {
    Some(alias) ->
      dict.get(scope.modules, alias) |> result.map(fn(path) { #(path, name) })
    None -> dict.get(scope.unqualified, name)
  }
}

/// The context a type or constructor names.
fn context_named(
  scope: Scope,
  qualifier: Option(String),
  name: String,
) -> Option(String) {
  case resolve(scope, qualifier, name) {
    Ok(#(path, name)) ->
      list.find_map(contexts, fn(entry) {
        case entry.0 == path && entry.1 == name {
          True -> Ok(entry.2)
          False -> Error(Nil)
        }
      })
      |> option.from_result
    Error(Nil) -> None
  }
}

fn annotated(scope: Scope, annotation: Option(glance.Type)) -> Option(String) {
  case annotation {
    Some(glance.NamedType(name:, module:, ..)) ->
      context_named(scope, module, name)
    _ -> None
  }
}

/// `env` with `name` bound to `context`, or shadowed when it holds none.
fn bind_name(
  env: Env,
  name: glance.AssignmentName,
  context: Option(String),
) -> Env {
  case name, context {
    glance.Named(name), Some(context) -> dict.insert(env, name, context)
    glance.Named(name), None -> dict.delete(env, name)
    glance.Discarded(_), _ -> env
  }
}

fn statements(
  scope: Scope,
  env: Env,
  body: List(glance.Statement),
) -> List(Read) {
  list.fold(body, #(env, []), fn(state, statement) {
    let #(env, found) = state
    let #(env, more) = statement_reads(scope, env, statement)
    #(env, list.append(found, more))
  }).1
}

fn statement_reads(
  scope: Scope,
  env: Env,
  statement: glance.Statement,
) -> #(Env, List(Read)) {
  case statement {
    glance.Expression(expression) -> #(
      env,
      expression_reads(scope, env, expression),
    )
    glance.Assert(_, expression, message) -> #(
      env,
      list.append(
        expression_reads(scope, env, expression),
        optional_reads(scope, env, message),
      ),
    )
    glance.Assignment(pattern:, annotation:, value:, ..) -> {
      let found =
        list.append(
          expression_reads(scope, env, value),
          pattern_reads(scope, pattern),
        )
      let context = case annotated(scope, annotation) {
        Some(context) -> Some(context)
        None ->
          case value {
            glance.Variable(_, name) ->
              dict.get(env, name) |> option.from_result
            _ -> None
          }
      }
      let env = case pattern {
        glance.PatternVariable(_, name) ->
          bind_name(env, glance.Named(name), context)
        _ -> shadow(env, pattern)
      }
      #(env, found)
    }
    glance.Use(patterns:, function:, ..) -> {
      let found =
        list.append(
          expression_reads(scope, env, function),
          list.flat_map(patterns, fn(item) {
            pattern_reads(scope, item.pattern)
          }),
        )
      let env =
        list.fold(patterns, env, fn(env, item) {
          case item.pattern {
            glance.PatternVariable(_, name) ->
              bind_name(
                env,
                glance.Named(name),
                annotated(scope, item.annotation),
              )
            pattern -> shadow(env, pattern)
          }
        })
      #(env, found)
    }
  }
}

fn optional_reads(
  scope: Scope,
  env: Env,
  expression: Option(glance.Expression),
) -> List(Read) {
  case expression {
    Some(expression) -> expression_reads(scope, env, expression)
    None -> []
  }
}

/// `env` without the variables `pattern` binds.
fn shadow(env: Env, pattern: glance.Pattern) -> Env {
  list.fold(bound(pattern), env, dict.delete)
}

fn bound(pattern: glance.Pattern) -> List(String) {
  case pattern {
    glance.PatternVariable(_, name) -> [name]
    glance.PatternTuple(_, elements) -> list.flat_map(elements, bound)
    glance.PatternList(_, elements, tail) ->
      list.append(
        list.flat_map(elements, bound),
        option.map(tail, bound) |> option.unwrap([]),
      )
    glance.PatternAssignment(_, inner, name) -> [name, ..bound(inner)]
    glance.PatternConcatenate(_, _, prefix, rest) ->
      list.filter_map(
        [option.unwrap(prefix, glance.Discarded("")), rest],
        fn(name) {
          case name {
            glance.Named(name) -> Ok(name)
            glance.Discarded(_) -> Error(Nil)
          }
        },
      )
    glance.PatternBitString(_, segments) ->
      list.flat_map(segments, fn(segment) { bound(segment.0) })
    glance.PatternVariant(arguments:, ..) ->
      list.flat_map(arguments, fn(argument) {
        case argument {
          glance.LabelledField(item:, ..) -> bound(item)
          glance.UnlabelledField(item) -> bound(item)
          glance.ShorthandField(label:, ..) -> [label]
        }
      })
    _ -> []
  }
}

/// The capability fields a record pattern of a context binds.
fn pattern_reads(scope: Scope, pattern: glance.Pattern) -> List(Read) {
  case pattern {
    glance.PatternVariant(location:, module:, constructor:, arguments:, ..) -> {
      let own = case context_named(scope, module, constructor) {
        Some(context) ->
          list.filter_map(arguments, fn(argument) {
            let label = case argument {
              glance.LabelledField(label:, ..) -> Ok(label)
              glance.ShorthandField(label:, ..) -> Ok(label)
              glance.UnlabelledField(_) -> Error(Nil)
            }
            use label <- result.try(label)
            use capability <- result.map(capability_of(context, label))
            Read(capability, label, context, location)
          })
        None -> []
      }
      list.append(
        own,
        list.flat_map(arguments, fn(argument) {
          case argument {
            glance.LabelledField(item:, ..) -> pattern_reads(scope, item)
            glance.UnlabelledField(item) -> pattern_reads(scope, item)
            glance.ShorthandField(..) -> []
          }
        }),
      )
    }
    glance.PatternTuple(_, elements) ->
      list.flat_map(elements, pattern_reads(scope, _))
    glance.PatternList(_, elements, tail) ->
      list.append(
        list.flat_map(elements, pattern_reads(scope, _)),
        option.map(tail, pattern_reads(scope, _)) |> option.unwrap([]),
      )
    glance.PatternAssignment(_, inner, _) -> pattern_reads(scope, inner)
    _ -> []
  }
}

fn expression_reads(
  scope: Scope,
  env: Env,
  expression: glance.Expression,
) -> List(Read) {
  let walk = expression_reads(scope, env, _)
  case expression {
    glance.FieldAccess(location, glance.Variable(_, name), label) ->
      case dict.get(env, name) {
        Ok(context) ->
          case capability_of(context, label) {
            Ok(capability) -> [Read(capability, label, context, location)]
            Error(Nil) -> []
          }
        Error(Nil) -> []
      }
    glance.FieldAccess(_, container, _) -> walk(container)
    glance.NegateInt(_, value) -> walk(value)
    glance.NegateBool(_, value) -> walk(value)
    glance.Block(_, body) -> statements(scope, env, body)
    glance.Panic(_, message) -> optional_reads(scope, env, message)
    glance.Todo(_, message) -> optional_reads(scope, env, message)
    glance.Echo(_, value, message) ->
      list.append(
        optional_reads(scope, env, value),
        optional_reads(scope, env, message),
      )
    glance.Tuple(_, [glance.String(..) as name, glance.Fn(..) as handler]) ->
      // A host route: `#(namespace, fn(context, method, arguments))`.
      list.append(
        walk(name),
        function_reads(scope, env, handler, route(handler)),
      )
    glance.Tuple(_, elements) -> list.flat_map(elements, walk)
    glance.List(_, elements, rest) ->
      list.append(
        list.flat_map(elements, walk),
        optional_reads(scope, env, rest),
      )
    glance.Fn(..) -> function_reads(scope, env, expression, None)
    glance.RecordUpdate(module:, constructor:, record:, fields: updates, ..) ->
      list.append(
        walk(record),
        list.flat_map(updates, fn(update) {
          case update.item {
            Some(item) ->
              argument_reads(
                scope,
                env,
                module,
                constructor,
                -1,
                Some(update.label),
                item,
              )
            None -> []
          }
        }),
      )
    glance.Call(_, function, arguments) -> {
      let target = case function {
        glance.Variable(_, name) -> Some(#(None, name))
        glance.FieldAccess(_, glance.Variable(_, qualifier), name) ->
          Some(#(Some(qualifier), name))
        _ -> None
      }
      list.append(
        walk(function),
        list.index_map(arguments, fn(argument, position) {
          let #(label, item) = case argument {
            glance.LabelledField(label:, item:, ..) -> #(
              Some(label),
              Some(item),
            )
            glance.UnlabelledField(item) -> #(None, Some(item))
            glance.ShorthandField(..) -> #(None, None)
          }
          case item, target {
            Some(item), Some(#(qualifier, name)) ->
              argument_reads(scope, env, qualifier, name, position, label, item)
            Some(item), None -> walk(item)
            None, _ -> []
          }
        })
          |> list.flatten,
      )
    }
    glance.TupleIndex(_, tuple, _) -> walk(tuple)
    glance.FnCapture(_, _, function, before, after) ->
      list.flatten([
        walk(function),
        list.flat_map(list.append(before, after), fn(argument) {
          case argument {
            glance.LabelledField(item:, ..) -> walk(item)
            glance.UnlabelledField(item) -> walk(item)
            glance.ShorthandField(..) -> []
          }
        }),
      ])
    glance.BitString(_, segments) ->
      list.flat_map(segments, fn(segment) { walk(segment.0) })
    glance.Case(_, subjects, clauses) ->
      list.append(
        list.flat_map(subjects, walk),
        list.flat_map(clauses, fn(clause) {
          let patterns = list.flatten(clause.patterns)
          let env = list.fold(patterns, env, shadow)
          list.flatten([
            list.flat_map(patterns, pattern_reads(scope, _)),
            optional_reads(scope, env, clause.guard),
            expression_reads(scope, env, clause.body),
          ])
        }),
      )
    glance.BinaryOperator(_, _, left, right) ->
      list.append(walk(left), walk(right))
    _ -> []
  }
}

/// The context a route handler's first parameter receives, when it takes
/// three.
fn route(handler: glance.Expression) -> Option(String) {
  case handler {
    glance.Fn(arguments: [_, _, _], ..) -> Some("host.Context")
    _ -> None
  }
}

/// Reads in an argument at `position` or with `label` of a call to the
/// constructor or function `name`. An anonymous function there that the SDK
/// calls with a context binds its first parameter to it.
fn argument_reads(
  scope: Scope,
  env: Env,
  qualifier: Option(String),
  name: String,
  position: Int,
  label: Option(String),
  item: glance.Expression,
) -> List(Read) {
  case item {
    glance.Fn(..) -> {
      let context = case resolve(scope, qualifier, name) {
        Ok(#(path, name)) ->
          list.find_map(callbacks, fn(entry) {
            case
              entry.0 == path
              && entry.1 == name
              && {
                { position >= 0 && entry.2 == position }
                || Some(entry.3) == label
              }
            {
              True -> Ok(entry.4)
              False -> Error(Nil)
            }
          })
          |> option.from_result
        Error(Nil) -> None
      }
      function_reads(scope, env, item, context)
    }
    _ -> expression_reads(scope, env, item)
  }
}

/// Reads in an anonymous function's body. Its annotated parameters bind
/// their context, and an unannotated first parameter binds `first`.
fn function_reads(
  scope: Scope,
  env: Env,
  function: glance.Expression,
  first: Option(String),
) -> List(Read) {
  case function {
    glance.Fn(arguments:, body:, ..) -> {
      let env =
        list.index_fold(arguments, env, fn(env, parameter, index) {
          let context = case annotated(scope, parameter.type_), index {
            Some(context), _ -> Some(context)
            None, 0 if parameter.type_ == None -> first
            None, _ -> None
          }
          bind_name(env, parameter.name, context)
        })
      statements(scope, env, body)
    }
    _ -> []
  }
}

/// The constructor names in a `pub const <constant>` list, written
/// qualified or not, with where each is written.
pub fn declared(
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
            glance.Variable(location, name) -> Ok(#(name, location))
            glance.FieldAccess(location, glance.Variable(..), name) ->
              Ok(#(name, location))
            _ -> Error(Nil)
          }
        })
      _ -> []
    }
  })
}
