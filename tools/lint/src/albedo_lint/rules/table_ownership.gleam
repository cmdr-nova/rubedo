//// A table created by an extension is read and written only by that
//// extension (robot-docs/extensions.md: an extension owns its tables).
//// Tables of the daemon's core are shared and not checked by that part.
////
//// SQL in an extension may also name only the tables the extension declares
//// in a `pub const tables` list, plus SQLite's own schema tables and
//// table-valued functions. It names no core table: an extension reads and
//// changes those through typed core and SDK operations.
////
//// A shared library's SQL and `tables` count as the extension directory's
//// that owns its tables (`layout.library_tables`), and a library that owns
//// none names no table.
////
//// SQL in an SDK module names no core table either, the tables a source
//// outside the SDK and every extension creates. Core keeps their schema and
//// runs every statement on them, and the SDK calls the operations it
//// injects (`sdk/core_tables`; robot-docs/extensions.md, "Core table
//// operations"). The SDK's own tables, such as `session_extensions`, stay
//// open to it.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import albedo_lint/sql
import glance
import gleam/dict
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import gleam/string
import glinter/rule

/// Table-valued functions SQL may read without declaring them.
const functions = ["json_each", "json_tree"]

/// A table an extension module's SQL names, where, and whether the SQL
/// writes it.
pub type Reference {
  Reference(table: String, location: glance.Span, written: Bool)
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_table_ownership",
    default_severity: rule.Warning,
    run: fn(module, source) {
      // Identical files share one source, so check it as each of them.
      index.paths_of(index, source)
      |> list.filter(layout.is_source)
      |> list.flat_map(fn(path) {
        let checked =
          rule.new(name: "albedo_table_ownership")
          |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
            on_expression(index, path, expression, span)
          })
        list.flatten([
          rule.visit_module(module:, schema: checked, source:).0,
          list.flat_map(module.constants, fn(constant) {
            check_constant(index, path, constant.definition.value)
          }),
          declared(index, path, module, source),
          owned(index, path, module),
          core_in_sdk(index, path, module, source),
        ])
      })
      |> list.unique
    },
  )
}

fn on_expression(
  index: Index,
  path: String,
  expression: glance.Expression,
  span: glance.Span,
) -> List(rule.RuleError) {
  case expression {
    glance.String(_, text) -> {
      let named = sql.fragment_tables(unescape(text))
      dict.to_list(index.table_owners(index))
      |> list.filter(fn(table) { layout.table_owner_of(path) != Ok(table.1) })
      |> list.filter(fn(table) { list.contains(named, table.0) })
      |> list.map(fn(table) {
        rule.error(
          message: table.0 <> " belongs to the " <> table.1 <> " extension",
          details: "Go through a function of the "
            <> table.1
            <> " extension that owns the table; the daemon only collects extension tables.",
          location: span,
        )
      })
    }
    _ -> []
  }
}

/// Constants hold SQL too, and a visitor only walks function bodies.
fn check_constant(
  index: Index,
  path: String,
  value: glance.Expression,
) -> List(rule.RuleError) {
  case value {
    glance.String(location, _) -> on_expression(index, path, value, location)
    glance.BinaryOperator(_, glance.Concatenate, left, right) ->
      list.append(
        check_constant(index, path, left),
        check_constant(index, path, right),
      )
    glance.List(_, elements, _) ->
      list.flat_map(elements, check_constant(index, path, _))
    _ -> []
  }
}

/// Errors for the tables an extension or shared library module names
/// without declaring them. A library's SQL names only the tables of the
/// directory that owns them, and a library that owns none names no table.
fn declared(
  index: Index,
  path: String,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  case layout.table_owner_of(path), layout.library_of(path) {
    Error(_), Ok(library) ->
      references(module, source)
      |> list.filter(fn(reference) { !exempt(reference.table) })
      |> list.map(fn(reference) {
        rule.error(
          message: reference.table
            <> " is a table the "
            <> library
            <> " library does not own",
          details: "A shared library owns tables only through the extension directory layout.library_tables names for it. Take what it needs as a parameter, or call the library that owns the table.",
          location: reference.location,
        )
      })
    Error(_), Error(_) -> []
    Ok(extension), _ ->
      undeclared(index, extension, module, source)
      |> list.map(fn(reference) {
        rule.error(
          message: reference.table
            <> " is not a table the "
            <> extension
            <> " extension declares",
          details: "Add it to the extension's `pub const tables` if the extension creates it. Reach a core table through a typed core or SDK operation that takes the extension's handle, and another extension's table through the shared library that owns it.",
          location: reference.location,
        )
      })
  }
}

/// Errors for the core tables an SDK module's SQL names.
fn core_in_sdk(
  index: Index,
  path: String,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  case layout.is_sdk(path) {
    False -> []
    True -> {
      let core = index.core_tables_of(index)
      references(module, source)
      |> list.filter(fn(reference) { set.contains(core, reference.table) })
      |> list.map(fn(reference) {
        rule.error(
          message: reference.table <> " is a core table",
          details: "Core keeps the schema of its tables and runs every statement on them. Add an operation to the area's record in sdk/core_tables, implement it next to the table's schema, and call it through storage.core (robot-docs/extensions.md, \"Core table operations\").",
          location: reference.location,
        )
      })
    }
  }
}

/// The references in `module` to tables `extension` does not declare.
fn undeclared(
  index: Index,
  extension: String,
  module: glance.Module,
  source: String,
) -> List(Reference) {
  let own = index.declared_by(index, extension)
  references(module, source)
  |> list.filter(fn(reference) {
    !list.contains(own, reference.table) && !exempt(reference.table)
  })
}

/// Tables an extension declares in `tables` without creating them, with
/// the reason each is allowed. Keep this list short and explained.
const adopted = [
  #(
    "links",
    "workspace_links",
    "The SDK's albedo_sdk/links owns the schema because core reads link groups for memory and work; the links extension initialises the table and is its only writer.",
  ),
  #(
    "rolling",
    "rolling_compaction_observation",
    "a table rolling created in earlier releases; its observation migration drops it, and nothing creates it now.",
  ),
]

/// Errors for each table a `pub const tables` list in `path` names that no
/// module of the extension creates. `tables` lists only the extension's own
/// tables, so it never makes a core table writable.
fn owned(
  index: Index,
  path: String,
  module: glance.Module,
) -> List(rule.RuleError) {
  case layout.table_owner_of(path) {
    Error(_) -> []
    Ok(extension) ->
      index.declared_list(module, "tables")
      |> list.filter_map(fn(declared) {
        let #(table, location) = declared
        let allowed =
          list.any(adopted, fn(entry) {
            entry.0 == extension && entry.1 == table
          })
        case dict.get(index.table_owners(index), table), allowed {
          Ok(owner), _ if owner == extension -> Error(Nil)
          _, True -> Error(Nil)
          _, False ->
            Ok(rule.error(
              message: table
                <> " is not a table the "
                <> extension
                <> " extension creates",
              details: "`tables` lists only tables a CREATE TABLE in the extension's own directory, or in the shared library whose tables it owns, makes. Read and change core tables through typed core or SDK operations.",
              location:,
            ))
        }
      })
  }
}

/// SQLite's own schema tables, pragma functions, and table-valued functions.
fn exempt(table: String) -> Bool {
  string.starts_with(table, "sqlite_")
  || string.starts_with(table, "pragma_")
  || list.contains(functions, table)
}

/// The tables a module's SQL names: each string, or chain of strings joined
/// with `<>`, that starts like a statement, and the literal table names given
/// to `forget_session` and `add_columns`.
pub fn references(module: glance.Module, source: String) -> List(Reference) {
  let renamed = renamed_helpers(module)
  let constants = string_constants(module)
  let schema =
    rule.new(name: "albedo_table_references")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      candidates(expression, span, renamed, constants)
    })
  let found =
    list.append(
      rule.visit_module(module:, schema:, source:).0,
      list.flat_map(module.constants, fn(constant) {
        let value = constant.definition.value
        candidates(value, value.location, renamed, constants)
      }),
    )
  // A string inside a chain is visited again on its own: keep the chain.
  let texts =
    list.filter(found, fn(item) { rule.error_message(item) == "sql" })
    |> list.filter(fn(item) {
      !list.any(found, fn(other) {
        rule.error_message(other) == "sql"
        && contains(rule.error_location(other), rule.error_location(item))
      })
    })
  let named =
    list.filter(found, fn(item) { rule.error_message(item) == "named" })
  list.append(
    list.flat_map(texts, fn(item) {
      sql.statement_uses(rule.error_details(item))
      |> list.map(fn(found) {
        Reference(found.0, rule.error_location(item), found.1 == sql.Write)
      })
    }),
    // `forget_session` deletes rows and `add_columns` alters the table.
    list.map(named, fn(item) {
      Reference(rule.error_details(item), rule.error_location(item), True)
    }),
  )
  |> list.unique
}

/// Whether `outer` strictly contains `inner`.
fn contains(outer: glance.Span, inner: glance.Span) -> Bool {
  outer != inner && outer.start <= inner.start && inner.end <= outer.end
}

/// What the visitor carries out of an expression: SQL text as a "sql" error
/// whose details are the text, and literal table names as "named" errors.
fn candidates(
  expression: glance.Expression,
  span: glance.Span,
  renamed: dict.Dict(String, String),
  constants: dict.Dict(String, String),
) -> List(rule.RuleError) {
  case expression {
    glance.String(_, _) | glance.BinaryOperator(_, glance.Concatenate, _, _) ->
      case chain(expression, constants) {
        Ok(text) -> [rule.error(message: "sql", details: text, location: span)]
        Error(_) -> []
      }
    glance.Call(_, function, arguments) ->
      case called(function, renamed) {
        Ok("forget_session") ->
          list.flat_map(arguments, fn(argument) {
            case argument {
              glance.UnlabelledField(glance.List(_, elements, _))
              | glance.LabelledField(_, _, glance.List(_, elements, _)) ->
                list.filter_map(elements, literal)
              _ -> []
            }
          })
        Ok("add_columns") ->
          case arguments {
            [_, glance.UnlabelledField(table), ..] ->
              result.map(literal(table), fn(found) { [found] })
              |> result.unwrap([])
            _ -> []
          }
        _ -> []
      }
      |> list.map(fn(found) {
        rule.error(message: "named", details: found.0, location: found.1)
      })
    _ -> []
  }
}

fn literal(
  expression: glance.Expression,
) -> Result(#(String, glance.Span), Nil) {
  case expression {
    glance.String(location, table) -> Ok(#(unescape(table), location))
    _ -> Error(Nil)
  }
}

/// The name of the function a call calls, qualified under any module alias
/// or not, through the name an unqualified import gave it.
fn called(
  function: glance.Expression,
  renamed: dict.Dict(String, String),
) -> Result(String, Nil) {
  case function {
    glance.FieldAccess(_, _, label) -> Ok(label)
    glance.Variable(_, name) ->
      Ok(dict.get(renamed, name) |> result.unwrap(name))
    _ -> Error(Nil)
  }
}

/// The local names a module gives the storage helpers it imports
/// unqualified under another name, such as `add_columns as grow`, to the
/// helpers' own names.
fn renamed_helpers(module: glance.Module) -> dict.Dict(String, String) {
  list.flat_map(module.imports, fn(definition) {
    let imported = definition.definition
    case list.contains(helper_modules, imported.module) {
      False -> []
      True ->
        list.filter_map(imported.unqualified_values, fn(value) {
          case value.alias {
            option.Some(alias) -> Ok(#(alias, value.name))
            option.None -> Error(Nil)
          }
        })
    }
  })
  |> dict.from_list
}

/// The modules whose `forget_session` and `add_columns` name tables.
const helper_modules = ["albedo_sdk/storage", "albedo_sdk/store"]

/// The text of a string or `<>` chain, with `?` for each part that is not a
/// literal; an error when no part is a literal. A part naming one of the
/// module's string constants is that constant's text, so a table name kept
/// in a constant is still read.
fn chain(
  expression: glance.Expression,
  constants: dict.Dict(String, String),
) -> Result(String, Nil) {
  let parts = flatten(expression, constants)
  case list.any(parts, result.is_ok) {
    True ->
      Ok(
        list.map(parts, fn(part) { result.unwrap(part, " ? ") })
        |> string.concat,
      )
    False -> Error(Nil)
  }
}

fn flatten(
  expression: glance.Expression,
  constants: dict.Dict(String, String),
) -> List(Result(String, Nil)) {
  case expression {
    glance.String(_, text) -> [Ok(unescape(text))]
    glance.BinaryOperator(_, glance.Concatenate, left, right) ->
      list.append(flatten(left, constants), flatten(right, constants))
    glance.Variable(_, name) ->
      case dict.get(constants, name) {
        Ok(text) -> [Ok(text)]
        Error(Nil) -> [Error(Nil)]
      }
    _ -> [Error(Nil)]
  }
}

/// The text of each of the module's constants that is a string, or a `<>`
/// chain of strings and earlier such constants.
fn string_constants(module: glance.Module) -> dict.Dict(String, String) {
  resolve_constants(module.constants, dict.new())
}

/// Constants may name others in any order, so resolve again until a pass
/// learns nothing new.
fn resolve_constants(
  constants: List(glance.Definition(glance.Constant)),
  known: dict.Dict(String, String),
) -> dict.Dict(String, String) {
  let next =
    list.fold(constants, known, fn(known, constant) {
      let parts = flatten(constant.definition.value, known)
      case list.all(parts, result.is_ok) {
        True ->
          dict.insert(
            known,
            constant.definition.name,
            string.concat(result.values(parts)),
          )
        False -> known
      }
    })
  case dict.size(next) == dict.size(known) {
    True -> next
    False -> resolve_constants(constants, next)
  }
}

/// The text a Gleam string literal stands for: glance keeps its escapes, and
/// SQL quotes identifiers with `\"`.
fn unescape(text: String) -> String {
  case string.contains(text, "\\") {
    False -> text
    True -> unescaped(text, "")
  }
}

fn unescaped(text: String, kept: String) -> String {
  case text {
    "" -> kept
    "\\\"" <> rest -> unescaped(rest, kept <> "\"")
    "\\\\" <> rest -> unescaped(rest, kept <> "\\")
    "\\n" <> rest -> unescaped(rest, kept <> "\n")
    "\\t" <> rest -> unescaped(rest, kept <> "\t")
    "\\r" <> rest -> unescaped(rest, kept <> "\r")
    "\\f" <> rest -> unescaped(rest, kept <> "\f")
    _ ->
      case string.pop_grapheme(text) {
        Ok(#(character, rest)) -> unescaped(rest, kept <> character)
        Error(_) -> kept
      }
  }
}

/// The tables SQL text names, without the names its `WITH` clauses define.
/// Text that does not start like a statement names none.
pub fn tables_named(text: String) -> List(String) {
  sql.statement_tables(text)
}
