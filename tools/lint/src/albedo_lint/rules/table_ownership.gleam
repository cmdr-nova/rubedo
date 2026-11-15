//// A table created by an extension is read and written only by that
//// extension (robot-docs/extensions.md: an extension owns its tables).
//// Tables of the daemon's core are shared and not checked by that part.
////
//// SQL in an extension may also name only the tables the extension declares
//// in a `pub const tables` list, plus SQLite's own schema tables and
//// table-valued functions. `storage_baseline.undeclared_tables` lists the
//// references that existed before declarations, and it may only shrink.

import albedo_lint/index.{type Index}
import albedo_lint/storage_baseline
import glance
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import glinter/rule

const statements = ["from ", "join ", "into ", "update ", "references "]

/// Keywords whose next identifier names a table the statement reads, writes,
/// or creates. A foreign key `REFERENCES` a table without using it, so a
/// reference to a core table such as `sessions` needs no declaration.
const table_keywords = ["from ", "join ", "into ", "update ", "table "]

/// How SQL text starts, after leading whitespace.
const sql_starts = [
  "select ", "insert ", "update ", "delete ", "create ", "alter ", "drop ",
  "with ", "replace ", "pragma ",
]

/// Words that follow a table keyword without naming a table.
const not_tables = [
  "", "set", "select", "values", "where", "or", "ignore", "if", "exists", "not",
  "of",
]

const word_characters = "abcdefghijklmnopqrstuvwxyz0123456789_."

/// Table-valued functions SQL may read without declaring them.
const functions = ["json_each", "json_tree"]

/// A table an extension module's SQL names, and where.
pub type Reference {
  Reference(table: String, location: glance.Span)
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_table_ownership",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let path = index.path_of(index, source)
      case string.starts_with(path, "src/") {
        False -> []
        True -> {
          let checked =
            rule.new(name: "albedo_table_ownership")
            |> rule.with_simple_expression_visitor(
              visitor: fn(expression, span) {
                on_expression(index, path, expression, span)
              },
            )
          list.flatten([
            rule.visit_module(module:, schema: checked, source:).0,
            list.flat_map(module.constants, fn(constant) {
              check_constant(index, path, constant.definition.value)
            }),
            declared(index, path, module, source),
          ])
        }
      }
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
      let sql = normalise(text)
      dict.to_list(index.table_owners)
      |> list.filter(fn(table) { index.extension_of(path) != Ok(table.1) })
      |> list.filter(fn(table) { names_table(sql, table.0) })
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

/// Whether the SQL reads or writes the table after a statement keyword.
fn names_table(sql: String, table: String) -> Bool {
  list.any(statements, fn(keyword) {
    case string.split(sql, keyword) {
      [_, ..after] ->
        list.any(after, fn(piece) {
          index.identifier(string.trim_start(piece)) == table
        })
      [] -> False
    }
  })
}

/// Errors for the tables an extension module names without declaring them,
/// and for baseline entries of this module that no longer match anything.
fn declared(
  index: Index,
  path: String,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  case index.extension_of(path) {
    Error(_) -> []
    Ok(extension) -> {
      let found = undeclared(index, extension, module, source)
      let baselined =
        list.filter_map(storage_baseline.undeclared_tables, fn(entry) {
          case entry.0 == path {
            True -> Ok(entry.1)
            False -> Error(Nil)
          }
        })
      let new =
        list.filter(found, fn(reference) {
          !list.contains(baselined, reference.table)
        })
        |> list.map(fn(reference) {
          rule.error(
            message: reference.table
              <> " is not a table the "
              <> extension
              <> " extension declares",
            details: "Add it to the extension's `pub const tables` if the extension owns it, or reach it through the SDK or the owning extension.",
            location: reference.location,
          )
        })
      let stale =
        list.filter(baselined, fn(table) {
          !list.any(found, fn(reference) { reference.table == table })
        })
        |> list.unique
        |> list.map(fn(table) {
          rule.error(
            message: "the storage baseline still lists "
              <> table
              <> " for this module",
            details: "Delete the entry from tools/lint/src/albedo_lint/storage_baseline.gleam; the baseline only shrinks.",
            location: glance.Span(0, 0),
          )
        })
      list.append(new, stale)
    }
  }
}

/// The references in `module` to tables `extension` does not declare.
pub fn undeclared(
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
  let schema =
    rule.new(name: "albedo_table_references")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      candidates(expression, span)
    })
  let found =
    list.append(
      rule.visit_module(module:, schema:, source:).0,
      list.flat_map(module.constants, fn(constant) {
        let value = constant.definition.value
        candidates(value, value.location)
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
      tables_named(rule.error_details(item))
      |> list.map(Reference(_, rule.error_location(item)))
    }),
    list.map(named, fn(item) {
      Reference(rule.error_details(item), rule.error_location(item))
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
) -> List(rule.RuleError) {
  case expression {
    glance.String(_, _) | glance.BinaryOperator(_, glance.Concatenate, _, _) ->
      case chain(expression) {
        Ok(text) -> [rule.error(message: "sql", details: text, location: span)]
        Error(_) -> []
      }
    glance.Call(_, function, arguments) ->
      case called(function) {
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
    glance.String(location, table) -> Ok(#(table, location))
    _ -> Error(Nil)
  }
}

/// The name of the function a call calls, qualified or not.
fn called(function: glance.Expression) -> Result(String, Nil) {
  case function {
    glance.FieldAccess(_, _, label) -> Ok(label)
    glance.Variable(_, name) -> Ok(name)
    _ -> Error(Nil)
  }
}

/// The text of a string or `<>` chain, with `?` for each part that is not a
/// literal; an error when no part is a literal.
fn chain(expression: glance.Expression) -> Result(String, Nil) {
  let parts = flatten(expression)
  case list.any(parts, result.is_ok) {
    True ->
      Ok(
        list.map(parts, fn(part) { result.unwrap(part, " ? ") })
        |> string.concat,
      )
    False -> Error(Nil)
  }
}

fn flatten(expression: glance.Expression) -> List(Result(String, Nil)) {
  case expression {
    glance.String(_, text) -> [Ok(text)]
    glance.BinaryOperator(_, glance.Concatenate, left, right) ->
      list.append(flatten(left), flatten(right))
    _ -> [Error(Nil)]
  }
}

fn normalise(text: String) -> String {
  string.lowercase(text)
  |> string.replace("\n", " ")
  |> string.replace("\t", " ")
}

/// The tables SQL text names after a table keyword, without the names its
/// common table expressions define. Text that does not start like a
/// statement names none.
pub fn tables_named(text: String) -> List(String) {
  let sql = normalise(text)
  let start = string.trim_start(sql)
  case list.any(sql_starts, string.starts_with(start, _)) {
    False -> []
    True -> {
      let local = local_names(sql)
      list.flat_map(table_keywords, fn(keyword) {
        string.split(" " <> sql, keyword)
        |> list.window_by_2
        |> list.map(fn(pair) {
          let #(before, after) = pair
          // A keyword that ends a longer word, such as `datefrom `, is not one.
          case string.last(before) {
            Ok(character) ->
              case string.contains(word_characters, character) {
                True -> ""
                False -> table_after(after)
              }
            Error(_) -> table_after(after)
          }
        })
      })
      |> list.filter(fn(table) {
        !list.contains(not_tables, table)
        && !list.contains(local, table)
        && !starts_with_digit(table)
      })
      |> list.unique
    }
  }
}

/// The identifier after a table keyword, past `if [not] exists`.
fn table_after(piece: String) -> String {
  let piece = string.trim_start(piece)
  let piece = case string.starts_with(piece, "if not exists ") {
    True -> string.drop_start(piece, 14)
    False ->
      case string.starts_with(piece, "if exists ") {
        True -> string.drop_start(piece, 10)
        False -> piece
      }
  }
  index.identifier(string.trim_start(piece))
}

/// The names a statement defines with `name AS (`, such as its common table
/// expressions.
fn local_names(sql: String) -> List(String) {
  case string.split(sql, " as (") {
    [] | [_] -> []
    pieces ->
      list.take(pieces, list.length(pieces) - 1)
      |> list.map(fn(piece) {
        string.trim_end(piece)
        |> string.reverse
        |> index.identifier
        |> string.reverse
      })
  }
}

fn starts_with_digit(text: String) -> Bool {
  case string.first(text) {
    Ok(character) -> string.contains("0123456789", character)
    Error(_) -> False
  }
}
