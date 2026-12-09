//// A small SQL reader for the table rules: it splits SQL text into tokens and
//// names the tables each statement reads, writes, or creates.
////
//// The tokenizer skips `--` and `/* */` comments, reads `"quoted"`,
//// `` `backtick` ``, and `[bracketed]` identifiers, and keeps the punctuation
//// that shapes a statement. A table is the name after `FROM`, `JOIN`,
//// `INTO`, `UPDATE`, or `TABLE`, each source of a comma-separated `FROM`
//// list, and the last part of a schema-qualified name such as `main.items`.
//// A `'single-quoted'` string in one of those places is a table name too, as
//// SQLite reads it; anywhere else a string literal is text. An unqualified
//// name a statement reads is not a table when the statement's `WITH` clause
//// defines it; a write target or a schema-qualified name always is. A
//// foreign key's `REFERENCES` target is not read. A CREATE INDEX or CREATE
//// TRIGGER header names its target table as a write.

import gleam/list
import gleam/string

pub type Token {
  /// An unquoted identifier or keyword, lowercased.
  Word(String)
  /// A quoted identifier, lowercased like an unquoted one, because SQLite
  /// compares table names without case.
  Quoted(String)
  /// A string literal, lowercased. SQLite reads one where a table name
  /// belongs as that name, so `DELETE FROM 'items'` deletes from items;
  /// anywhere else it is text.
  Literal(String)
  /// `(`, `)`, `,`, `;`, or `.`.
  Punct(String)
  /// Anything else: numbers, operators, and parameters.
  Other
}

/// How a statement uses a table it names.
pub type Use {
  /// The statement only reads the table.
  Read
  /// The statement inserts, replaces, updates, or deletes rows of the
  /// table, or creates or alters it.
  Write
  /// The statement drops the table.
  Drop
}

/// The first words of text that reads as a statement.
const statement_starts = [
  "select", "insert", "update", "delete", "create", "alter", "drop", "with",
  "replace", "pragma",
]

/// Words that never name a table where one could follow, and never alias a
/// source in a `FROM` list.
const reserved = [
  "all", "and", "as", "asc", "begin", "between", "by", "case", "cross",
  "default", "desc", "distinct", "do", "else", "end", "except", "exists", "from",
  "full", "glob", "group", "having", "if", "ignore", "in", "indexed", "inner",
  "intersect", "into", "is", "join", "left", "like", "limit", "natural", "not",
  "null", "of", "offset", "on", "or", "order", "outer", "recursive", "replace",
  "returning", "right", "select", "set", "then", "union", "using", "values",
  "when", "where", "window", "with",
]

const word_characters =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$"

const digits = "0123456789"

/// Table uses in SQL text whose first tokens identify a statement or
/// transaction control command. Ignore surrounding prose in runtime strings.
pub fn statement_uses(text: String) -> List(#(String, Use)) {
  let all = tokens(text)
  case all {
    [Word(first), ..] ->
      case
        list.contains(statement_starts, first) || control_statement(text, all)
      {
        True -> uses_in(all)
        False -> []
      }
    _ -> []
  }
}

/// A statement, including parameterless SQLite control or scalar reads.
pub fn is_statement(text: String) -> Bool {
  let all = tokens(text)
  case control_statement(text, all), all {
    True, _ -> True
    _, [Word("pragma"), Word(_), ..] -> True
    _, [Word("select"), Other, ..]
    | _, [Word("select"), Literal(_), ..]
    | _, [Word("select"), Word(_), Punct("("), ..]
    -> True
    _, [Word("update"), ..] as statement ->
      list.contains(statement, Word("set")) && uses_in(statement) != []
    _, _ -> statement_uses(text) != []
  }
}

// Short control commands overlap ordinary labels and prose. A comment,
// terminator, or uppercase keyword supplies evidence for ambiguous forms.
fn control_statement(text: String, all: List(Token)) -> Bool {
  let trimmed = string.trim(text)
  let marked =
    string.starts_with(trimmed, "--")
    || string.starts_with(trimmed, "/*")
    || list.contains(all, Punct(";"))
  case list.take_while(all, fn(token) { token != Punct(";") }) {
    [Word("begin"), ..rest] -> begin_control(rest, trimmed, marked)
    [Word("commit"), ..rest] -> tx_control("commit", rest, trimmed, marked)
    [Word("rollback"), ..rest] -> tx_control("rollback", rest, trimmed, marked)
    [Word("savepoint"), name] -> control_name(name)
    [Word("release"), ..rest] -> release_control(rest, trimmed, marked)
    [Word("vacuum"), ..rest] -> vacuum_control(rest, trimmed, marked)
    _ -> False
  }
}

fn begin_control(rest: List(Token), trimmed: String, marked: Bool) -> Bool {
  case rest {
    [] -> marked || trimmed == "BEGIN"
    [Word("transaction")] -> True
    [Word("deferred"), ..]
    | [Word("immediate"), ..]
    | [Word("exclusive"), ..] -> True
    _ -> False
  }
}

fn tx_control(
  command: String,
  rest: List(Token),
  trimmed: String,
  marked: Bool,
) -> Bool {
  case rest {
    [] -> marked || trimmed == string.uppercase(command)
    [Word("transaction")] -> True
    _ -> False
  }
}

fn release_control(rest: List(Token), trimmed: String, marked: Bool) -> Bool {
  case rest {
    [Word("savepoint"), name] -> control_name(name)
    [Word(_)] -> marked || string.starts_with(trimmed, "RELEASE ")
    [Quoted(_)] | [Literal(_)] -> True
    _ -> False
  }
}

fn vacuum_control(rest: List(Token), trimmed: String, marked: Bool) -> Bool {
  case rest {
    [] -> marked || trimmed == "VACUUM"
    [Word("main")] | [Word("temp")] | [Quoted(_)] -> True
    [Word("into"), target] -> vacuum_target(target)
    [name, Word("into"), target] -> control_name(name) && vacuum_target(target)
    [Word(_)] -> marked || string.starts_with(trimmed, "VACUUM ")
    _ -> False
  }
}

fn control_name(token: Token) -> Bool {
  case token {
    Word(_) | Quoted(_) | Literal(_) -> True
    _ -> False
  }
}

fn vacuum_target(token: Token) -> Bool {
  case token {
    Quoted(_) | Literal(_) | Other -> True
    _ -> False
  }
}

/// The tables `text` names wherever it starts, for fragments of SQL.
pub fn fragment_tables(text: String) -> List(String) {
  fragment_uses(text) |> list.map(fn(found) { found.0 }) |> list.unique
}

pub fn fragment_uses(text: String) -> List(#(String, Use)) {
  uses_in(tokens(text))
}

/// A table a statement names: how it uses it, and whether a schema
/// qualifies it.
type Named {
  Named(table: String, how: Use, qualified: Bool)
}

fn uses_in(all: List(Token)) -> List(#(String, Use)) {
  statements(all, [], [])
  |> list.flat_map(fn(statement) {
    let local = common_names(statement)
    sources(statement, Other, ddl_targets(statement))
    // Only an unqualified read resolves to a name the statement's `WITH`
    // defines. A write target or a schema-qualified name is a table.
    |> list.filter(fn(found) {
      found.how == Write
      || found.qualified
      || !list.contains(local, found.table)
    })
    |> list.map(fn(found) { #(found.table, found.how) })
  })
  |> list.unique
}

// Tokens.

/// The tokens of `text`, without comments or whitespace.
pub fn tokens(text: String) -> List(Token) {
  lex(text, []) |> list.reverse
}

fn lex(text: String, found: List(Token)) -> List(Token) {
  case text {
    "" -> found
    "--" <> rest -> lex(after(rest, "\n"), found)
    "/*" <> rest -> lex(after(rest, "*/"), found)
    "'" <> rest -> {
      let #(text, rest) = enclosed(rest, "'", "")
      lex(rest, [Literal(string.lowercase(text)), ..found])
    }
    "\"" <> rest -> quoted(rest, "\"", found)
    "`" <> rest -> quoted(rest, "`", found)
    "[" <> rest -> quoted(rest, "]", found)
    "(" <> rest -> lex(rest, [Punct("("), ..found])
    ")" <> rest -> lex(rest, [Punct(")"), ..found])
    "," <> rest -> lex(rest, [Punct(","), ..found])
    ";" <> rest -> lex(rest, [Punct(";"), ..found])
    "." <> rest -> lex(rest, [Punct("."), ..found])
    _ -> lex_other(text, found)
  }
}

fn lex_other(text: String, found: List(Token)) -> List(Token) {
  case string.pop_grapheme(text) {
    Error(_) -> found
    Ok(#(character, rest)) ->
      case is_space(character), is_word(character) {
        True, _ -> lex(rest, found)
        False, True -> lex_word(character, rest, found)
        False, False -> lex(rest, [Other, ..found])
      }
  }
}

fn lex_word(
  character: String,
  rest: String,
  found: List(Token),
) -> List(Token) {
  let #(word, rest) = word(rest, character)
  case string.contains(digits, character) {
    // A number, such as `1` or `1e5`, is not a name.
    True -> lex(rest, [Other, ..found])
    False -> lex(rest, [Word(string.lowercase(word)), ..found])
  }
}

fn ddl_on_target(rest: List(Token)) -> List(Named) {
  let after_name = case past_exists(rest) {
    [_, Punct("."), _, ..body] -> body
    [_, ..body] -> body
    [] -> []
  }
  case list.drop_while(after_name, fn(token) { token != Word("on") }) {
    [Word("on"), ..target] -> one(target) |> used(Write)
    _ -> []
  }
}

fn definition_body(defined: String, body: List(Token)) -> List(String) {
  case past_materialized(body) {
    [Punct("("), ..inner] ->
      case closed(inner, 1) {
        [Punct(","), ..more] -> [defined, ..definitions(more)]
        _ -> [defined]
      }
    _ -> []
  }
}

fn quoted(text: String, close: String, found: List(Token)) -> List(Token) {
  let #(name, rest) = enclosed(text, close, "")
  lex(rest, [Quoted(string.lowercase(name)), ..found])
}

/// The text before `close`, and what follows it. A doubled `'`, `"`, or
/// `` ` `` stands for one inside the quotes. Unclosed text runs to the end.
fn enclosed(text: String, close: String, kept: String) -> #(String, String) {
  case string.split_once(text, close) {
    Error(_) -> #(kept <> text, "")
    Ok(#(before, rest)) ->
      case close != "]" && string.starts_with(rest, close) {
        True ->
          enclosed(
            string.drop_start(rest, string.length(close)),
            close,
            kept <> before <> close,
          )
        False -> #(kept <> before, rest)
      }
  }
}

/// The text after the first `end`, or nothing when it never comes.
fn after(text: String, end: String) -> String {
  case string.split_once(text, end) {
    Ok(#(_, rest)) -> rest
    Error(_) -> ""
  }
}

fn word(text: String, kept: String) -> #(String, String) {
  case string.pop_grapheme(text) {
    Ok(#(character, rest)) ->
      case is_word(character) {
        True -> word(rest, kept <> character)
        False -> #(kept, text)
      }
    Error(_) -> #(kept, text)
  }
}

fn is_word(character: String) -> Bool {
  string.contains(word_characters, character)
  || string.code_unit_size(character) > 1
}

fn is_space(character: String) -> Bool {
  character == " "
  || character == "\n"
  || character == "\t"
  || character == "\r"
  || character == "\f"
}

// Statements.

/// The statements of a token list, split at `;`.
fn statements(
  all: List(Token),
  current: List(Token),
  done: List(List(Token)),
) -> List(List(Token)) {
  case all {
    [] -> list.reverse([list.reverse(current), ..done])
    [Punct(";"), ..rest] ->
      statements(rest, [], [list.reverse(current), ..done])
    [token, ..rest] -> statements(rest, [token, ..current], done)
  }
}

/// The tables a statement names after a table keyword, and how it uses
/// them. `previous` is the token before `all`.
fn sources(
  all: List(Token),
  previous: Token,
  found: List(Named),
) -> List(Named) {
  case all {
    [] -> list.reverse(found)
    [token, ..rest] -> {
      let named = source_named(token, previous, rest)
      sources(rest, token, list.append(list.reverse(named), found))
    }
  }
}

fn source_named(
  token: Token,
  previous: Token,
  rest: List(Token),
) -> List(Named) {
  case token, previous {
    // `DELETE FROM items` deletes from items.
    Word("from"), Word("delete") -> one(rest) |> used(Write)
    // `IS [NOT] DISTINCT FROM` compares values.
    Word("from"), Word("distinct") -> []
    Word("from"), _ -> from_list(rest) |> used(Read)
    Word("join"), _ -> one(rest) |> used(Read)
    Word("into"), _ -> one(rest) |> used(Write)
    Word("update"), _ -> one(past_conflict(rest)) |> used(Write)
    Word("table"), Word("drop") -> one(past_exists(rest)) |> used(Drop)
    Word("table"), _ -> one(past_exists(rest)) |> used(Write)
    _, _ -> []
  }
}

fn ddl_targets(statement: List(Token)) -> List(Named) {
  case statement {
    [Word("create"), ..header] -> {
      let header = case header {
        [Word(option), ..rest]
          if option == "temp" || option == "temporary" || option == "unique"
        -> rest
        _ -> header
      }
      case header {
        [Word(kind), ..rest] if kind == "index" || kind == "trigger" ->
          ddl_on_target(rest)
        _ -> []
      }
    }
    _ -> []
  }
}

fn used(tables: List(#(String, Bool)), how: Use) -> List(Named) {
  list.map(tables, fn(table) { Named(table.0, how, table.1) })
}

/// `UPDATE OR IGNORE items` updates items.
fn past_conflict(all: List(Token)) -> List(Token) {
  case all {
    [Word("or"), _, ..rest] -> rest
    _ -> all
  }
}

fn past_exists(all: List(Token)) -> List(Token) {
  case all {
    [Word("if"), Word("not"), Word("exists"), ..rest] -> rest
    [Word("if"), Word("exists"), ..rest] -> rest
    _ -> all
  }
}

fn one(all: List(Token)) -> List(#(String, Bool)) {
  case table(all) {
    Ok(#(name, qualified, _)) -> [#(name, qualified)]
    Error(_) -> []
  }
}

/// A table name at the start of `all`, whether a schema qualifies it, and
/// the tokens after it.
fn table(all: List(Token)) -> Result(#(String, Bool, List(Token)), Nil) {
  case all {
    [first, Punct("."), second, ..rest] ->
      case table_name(first), table_name(second) {
        Ok(_), Ok(table) -> Ok(#(table, True, rest))
        _, _ -> Error(Nil)
      }
    [first, ..rest] ->
      case table_name(first) {
        Ok(table) -> Ok(#(table, False, rest))
        Error(_) -> Error(Nil)
      }
    [] -> Error(Nil)
  }
}

/// A name where a table belongs, where a string literal is a name too.
fn table_name(token: Token) -> Result(String, Nil) {
  case token {
    Literal(text) -> Ok(text)
    _ -> name(token)
  }
}

fn name(token: Token) -> Result(String, Nil) {
  case token {
    Quoted(name) -> Ok(name)
    Word(word) ->
      case list.contains(reserved, word) {
        True -> Error(Nil)
        False -> Ok(word)
      }
    _ -> Error(Nil)
  }
}

/// The tables of a `FROM` list: each source, its arguments or alias skipped,
/// up to the first that is not followed by a comma. A parenthesised source
/// names none here: the scan reads its inside on its own.
fn from_list(all: List(Token)) -> List(#(String, Bool)) {
  case all {
    [Punct("("), ..rest] -> next_source(alias(closed(rest, 1)))
    _ ->
      case table(all) {
        Ok(#(name, qualified, rest)) -> [
          #(name, qualified),
          ..next_source(alias(arguments(rest)))
        ]
        Error(_) -> []
      }
  }
}

fn next_source(all: List(Token)) -> List(#(String, Bool)) {
  case all {
    [Punct(","), ..rest] -> from_list(rest)
    _ -> []
  }
}

/// A table-valued function's arguments, such as `json_each(?)`.
fn arguments(all: List(Token)) -> List(Token) {
  case all {
    [Punct("("), ..rest] -> closed(rest, 1)
    _ -> all
  }
}

fn alias(all: List(Token)) -> List(Token) {
  let all = case all {
    [Word("as"), ..rest] -> rest
    _ -> all
  }
  case all {
    [token, ..rest] ->
      case name(token) {
        Ok(_) -> rest
        Error(_) -> all
      }
    [] -> all
  }
}

/// The tokens after the `)` that closes `depth` open parentheses.
fn closed(all: List(Token), depth: Int) -> List(Token) {
  case all, depth {
    _, 0 -> all
    [], _ -> []
    [Punct("("), ..rest], _ -> closed(rest, depth + 1)
    [Punct(")"), ..rest], _ -> closed(rest, depth - 1)
    [_, ..rest], _ -> closed(rest, depth)
  }
}

// Common table expressions.

/// The names the statement's `WITH` clauses define:
/// `WITH [RECURSIVE] name [(columns)] AS [NOT] [MATERIALIZED] (...)`, each
/// separated by a comma.
fn common_names(statement: List(Token)) -> List(String) {
  case statement {
    [] -> []
    [Word("with"), Word("recursive"), ..rest] | [Word("with"), ..rest] ->
      list.append(definitions(rest), common_names(rest))
    [_, ..rest] -> common_names(rest)
  }
}

fn definitions(all: List(Token)) -> List(String) {
  case all {
    [first, ..rest] ->
      case name(first) {
        Error(_) -> []
        Ok(defined) -> {
          let rest = case rest {
            [Punct("("), ..columns] -> closed(columns, 1)
            _ -> rest
          }
          case rest {
            [Word("as"), ..body] -> definition_body(defined, body)
            _ -> []
          }
        }
      }
    [] -> []
  }
}

fn past_materialized(all: List(Token)) -> List(Token) {
  case all {
    [Word("not"), Word("materialized"), ..rest] -> rest
    [Word("materialized"), ..rest] -> rest
    _ -> all
  }
}
