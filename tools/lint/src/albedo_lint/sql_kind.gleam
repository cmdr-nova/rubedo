//// Classifies Marmot `.sql` sources as read-only (`SqlRead`), mutating
//// (`SqlWrite`), or unclassified (`SqlUnknown`) for `albedo_store_discipline`.

import albedo_lint/layout
import albedo_lint/sql
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/string

/// Whether a Marmot `.sql` file runs read-only queries, mutating statements,
/// or something that cannot be classified as safe for a reader connection.
pub type SqlKind {
  SqlRead
  SqlWrite
  SqlUnknown
}

const sql_write_verbs = [
  "insert", "update", "delete", "replace", "create", "drop", "alter", "reindex",
  "vacuum", "analyze", "attach", "detach", "begin", "commit", "end", "rollback",
  "savepoint", "release",
]

const sql_mutating_pragmas = [
  "wal_checkpoint", "optimize", "shrink_memory", "incremental_vacuum",
]

pub fn classify_sources(
  sources: List(#(String, String)),
) -> Dict(#(String, String), SqlKind) {
  list.filter_map(sources, fn(file) {
    let #(path, source) = file
    use target <- result.try(generated_sql_target(path))
    use kind <- result.map(classify_sql(source))
    #(target, kind)
  })
  |> dict.from_list
}

fn generated_sql_target(path: String) -> Result(#(String, String), Nil) {
  use <- bool.guard(!string.ends_with(path, ".sql"), Error(Nil))
  use module_path <- result.try(layout.module_of(path))
  case string.split(module_path, "/") |> list.reverse {
    [function, "sql", ..reversed_prefix] ->
      case list.reverse(reversed_prefix) {
        [top] -> Ok(#(top <> "/generated/sql/" <> top <> "_sql", function))
        [top, ..mid] ->
          Ok(#(
            top <> "/generated/sql/" <> string.join(mid, "/") <> "_sql",
            function,
          ))
        [] -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn classify_sql(source: String) -> Result(SqlKind, Nil) {
  let is_fragment =
    string.split(source, "\n")
    |> list.any(fn(line) {
      string.starts_with(string.trim(line), "-- albedo: fragment")
    })
  use <- bool.guard(is_fragment, Error(Nil))
  let statements =
    sql.tokens(source)
    |> split_top_level_statements(0, [], [])
    |> list.filter(fn(statement) { statement != [] })
  case statements {
    [] -> Ok(SqlUnknown)
    _ -> {
      let kinds = list.map(statements, classify_sql_statement)
      case list.contains(kinds, SqlWrite), list.contains(kinds, SqlUnknown) {
        True, _ -> Ok(SqlWrite)
        False, True -> Ok(SqlUnknown)
        False, False -> Ok(SqlRead)
      }
    }
  }
}

fn split_top_level_statements(
  tokens: List(sql.Token),
  depth: Int,
  current: List(sql.Token),
  done: List(List(sql.Token)),
) -> List(List(sql.Token)) {
  case tokens {
    [] -> list.reverse([list.reverse(current), ..done])
    [sql.Punct(";"), ..rest] if depth == 0 ->
      split_top_level_statements(rest, 0, [], [list.reverse(current), ..done])
    [sql.Punct("(") as token, ..rest] ->
      split_top_level_statements(rest, depth + 1, [token, ..current], done)
    [sql.Punct(")") as token, ..rest] ->
      split_top_level_statements(
        rest,
        case depth > 0 {
          True -> depth - 1
          False -> 0
        },
        [token, ..current],
        done,
      )
    [token, ..rest] ->
      split_top_level_statements(rest, depth, [token, ..current], done)
  }
}

fn classify_sql_statement(tokens: List(sql.Token)) -> SqlKind {
  case tokens {
    [sql.Word("explain"), sql.Word("query"), sql.Word("plan"), ..rest] ->
      classify_sql_statement(rest)
    [sql.Word("explain"), ..rest] -> classify_sql_statement(rest)
    [sql.Word("with"), sql.Word("recursive"), ..rest]
    | [sql.Word("with"), ..rest] -> classify_with_statement(rest)
    [sql.Word("select"), ..] | [sql.Word("values"), ..] -> SqlRead
    [sql.Word("pragma"), ..rest] -> classify_pragma(rest)
    [sql.Word(verb), ..] ->
      case list.contains(sql_write_verbs, verb) {
        True -> SqlWrite
        False -> SqlUnknown
      }
    _ -> SqlUnknown
  }
}

fn classify_with_statement(tokens: List(sql.Token)) -> SqlKind {
  case skip_cte_list(tokens) {
    Ok([sql.Word("select"), ..]) | Ok([sql.Word("values"), ..]) -> SqlRead
    Ok([sql.Word(verb), ..])
      if verb == "insert"
      || verb == "update"
      || verb == "delete"
      || verb == "replace"
    -> SqlWrite
    _ -> SqlUnknown
  }
}

fn skip_cte_list(tokens: List(sql.Token)) -> Result(List(sql.Token), Nil) {
  use after_name <- result.try(case tokens {
    [sql.Word(_), ..rest] | [sql.Quoted(_), ..rest] -> Ok(rest)
    _ -> Error(Nil)
  })
  use after_cols <- result.try(case after_name {
    [sql.Punct("("), ..inner] -> skip_balanced_parens(inner, 1)
    _ -> Ok(after_name)
  })
  use after_as <- result.try(case after_cols {
    [sql.Word("as"), sql.Word("not"), sql.Word("materialized"), ..rest] ->
      Ok(rest)
    [sql.Word("as"), sql.Word("materialized"), ..rest] -> Ok(rest)
    [sql.Word("as"), ..rest] -> Ok(rest)
    _ -> Error(Nil)
  })
  use after_body <- result.try(case after_as {
    [sql.Punct("("), ..inner] -> skip_balanced_parens(inner, 1)
    _ -> Error(Nil)
  })
  case after_body {
    [sql.Punct(","), ..more] -> skip_cte_list(more)
    _ -> Ok(after_body)
  }
}

fn skip_balanced_parens(
  tokens: List(sql.Token),
  depth: Int,
) -> Result(List(sql.Token), Nil) {
  case tokens, depth {
    _, 0 -> Ok(tokens)
    [], _ -> Error(Nil)
    [sql.Punct("("), ..rest], _ -> skip_balanced_parens(rest, depth + 1)
    [sql.Punct(")"), ..rest], _ -> skip_balanced_parens(rest, depth - 1)
    [_, ..rest], _ -> skip_balanced_parens(rest, depth)
  }
}

fn classify_pragma(rest: List(sql.Token)) -> SqlKind {
  case rest {
    [] -> SqlUnknown
    [name] -> pragma_read_or_write(name)
    [schema, sql.Punct("."), name] ->
      case is_sql_identifier(schema) {
        True -> pragma_read_or_write(name)
        False -> SqlWrite
      }
    _ -> SqlWrite
  }
}

fn pragma_read_or_write(name: sql.Token) -> SqlKind {
  case name {
    sql.Word(word) | sql.Quoted(word) ->
      case list.contains(sql_mutating_pragmas, word) {
        True -> SqlWrite
        False -> SqlRead
      }
    _ -> SqlWrite
  }
}

fn is_sql_identifier(token: sql.Token) -> Bool {
  case token {
    sql.Word(_) | sql.Quoted(_) -> True
    _ -> False
  }
}
