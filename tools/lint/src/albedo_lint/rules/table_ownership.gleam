//// A table created by an extension is read and written only by that
//// extension (robot-docs/extensions.md: an extension owns its tables).
//// Tables of the daemon's core are shared and not checked by that part.
////
//// SQL in an extension may also name only the tables the extension declares
//// in a `pub const tables` list, plus SQLite's own schema tables and
//// table-valued functions. It may read, but not write, the core tables the
//// extension declares in a `pub const reads` list, and that list may name
//// only tables no extension creates. `storage_baseline.undeclared_tables`
//// lists the references that existed before declarations, and it may only
//// shrink.

import albedo_lint/index.{type Index}
import albedo_lint/sql
import albedo_lint/storage_baseline
import glance
import gleam/dict
import gleam/list
import gleam/option
import gleam/result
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
      |> list.filter(string.starts_with(_, "src/"))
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
          core_reads(index, path, module),
          owned(index, path, module),
          missing_baseline(index, path),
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
      dict.to_list(index.table_owners)
      |> list.filter(fn(table) { index.extension_of(path) != Ok(table.1) })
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
      let reads = index.reads_by(index, extension)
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
          case list.contains(reads, reference.table) {
            True ->
              rule.error(
                message: "the "
                  <> extension
                  <> " extension writes "
                  <> reference.table
                  <> ", a core table it only reads",
                details: "Change a core table through a typed core or SDK operation, not extension SQL.",
                location: reference.location,
              )
            False ->
              rule.error(
                message: reference.table
                  <> " is not a table the "
                  <> extension
                  <> " extension declares",
                details: "Add it to the extension's `pub const tables` if the extension owns it, to its `pub const reads` if it only reads a core table, or reach it through the SDK or the owning extension.",
                location: reference.location,
              )
          }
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

/// The references in `module` to tables `extension` does not declare, and
/// the writes to core tables it declares only as reads.
pub fn undeclared(
  index: Index,
  extension: String,
  module: glance.Module,
  source: String,
) -> List(Reference) {
  let own = index.declared_by(index, extension)
  let reads = index.reads_by(index, extension)
  references(module, source)
  |> list.filter(fn(reference) {
    !list.contains(own, reference.table)
    && !exempt(reference.table)
    && !{ list.contains(reads, reference.table) && !reference.written }
  })
}

/// Errors for each table a `pub const reads` list in `path` names that is
/// not a core table: one an extension creates, or one the extension also
/// lists in `tables`.
fn core_reads(
  index: Index,
  path: String,
  module: glance.Module,
) -> List(rule.RuleError) {
  case index.extension_of(path) {
    Error(_) -> []
    Ok(extension) -> {
      let own = index.declared_by(index, extension)
      index.declared_list(module, "reads")
      |> list.filter_map(fn(read) {
        let #(table, location) = read
        case list.contains(own, table), dict.get(index.table_owners, table) {
          True, _ ->
            Ok(rule.error(
              message: table
                <> " is in both the tables and the reads of the "
                <> extension
                <> " extension",
              details: "List a table the extension creates in `tables`, and a core table it only reads in `reads`.",
              location:,
            ))
          False, Error(_) -> Error(Nil)
          False, Ok(owner) if owner == extension ->
            Ok(rule.error(
              message: table
                <> " is a table the "
                <> extension
                <> " extension creates, not a core table",
              details: "Declare the extension's own tables in its `pub const tables`.",
              location:,
            ))
          False, Ok(owner) ->
            Ok(rule.error(
              message: table
                <> " belongs to the "
                <> owner
                <> " extension, not the core",
              details: "`reads` lists only core tables. Reach another extension's tables through its public feature, which runs its SQL under the owner's handle.",
              location:,
            ))
        }
      })
    }
  }
}

/// Tables an extension declares in `tables` without creating them, with
/// the reason each is allowed. Keep this list short and explained.
const adopted = [
  #(
    "links",
    "workspace_links",
    "src/albedo/harness/links.gleam owns the schema because core reads link groups for memory and work; the links extension initialises the table and is its only writer.",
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
  case index.extension_of(path) {
    Error(_) -> []
    Ok(extension) ->
      index.declared_list(module, "tables")
      |> list.filter_map(fn(declared) {
        let #(table, location) = declared
        let allowed =
          list.any(adopted, fn(entry) {
            entry.0 == extension && entry.1 == table
          })
        case dict.get(index.table_owners, table), allowed {
          Ok(owner), _ if owner == extension -> Error(Nil)
          _, True -> Error(Nil)
          _, False ->
            Ok(rule.error(
              message: table
                <> " is not a table the "
                <> extension
                <> " extension creates",
              details: "`tables` lists only tables a CREATE TABLE in the extension's own directory makes. Declare a core table it reads in `reads`, and change core tables through a typed core or SDK operation.",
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
  let schema =
    rule.new(name: "albedo_table_references")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      candidates(expression, span, renamed)
    })
  let found =
    list.append(
      rule.visit_module(module:, schema:, source:).0,
      list.flat_map(module.constants, fn(constant) {
        let value = constant.definition.value
        candidates(value, value.location, renamed)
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
) -> List(rule.RuleError) {
  case expression {
    glance.String(_, _) | glance.BinaryOperator(_, glance.Concatenate, _, _) ->
      case chain(expression) {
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
const helper_modules = ["albedo/harness/sdk/storage", "albedo/harness/sdk/store"]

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
    glance.String(_, text) -> [Ok(unescape(text))]
    glance.BinaryOperator(_, glance.Concatenate, left, right) ->
      list.append(flatten(left), flatten(right))
    _ -> [Error(Nil)]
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

/// Baseline entries for paths the index no longer has, which no module
/// check can see. They are reported once, on `sdk/storage`.
fn missing_baseline(index: Index, path: String) -> List(rule.RuleError) {
  case path == index.baseline_anchor {
    False -> []
    True ->
      list.map(storage_baseline.undeclared_tables, fn(entry) { entry.0 })
      |> list.unique
      |> list.filter(fn(listed) { !index.has_path(index, listed) })
      |> list.map(fn(listed) {
        rule.error(
          message: "the storage baseline lists tables for "
            <> listed
            <> ", which does not exist",
          details: "Delete its entries from undeclared_tables in tools/lint/src/albedo_lint/storage_baseline.gleam; the baseline only shrinks.",
          location: glance.Span(0, 0),
        )
      })
  }
}
