//// Safe failsafe-schema YAML document parsing for frontmatter. Rejects YAML
//// anchors and aliases during tokenization before value construction so alias
//// references cannot expand.

import albedo_protect
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/result
import gleam/string

/// A failsafe YAML term with binary scalars. Lists represent both mappings
/// (as lists of `Pair` entries) and sequences, matching yamerl's empty `[]`.
pub type Node {
  Text(String)
  Null
  Items(List(Node))
  Pair(Node, Node)
  Other
}

/// Why parsing a single failsafe YAML document failed.
pub type Error {
  AliasesUnsupported
  AnchorsUnsupported
  Invalid
}

/// Parse one failsafe YAML document, rejecting anchors and aliases before
/// constructing values.
pub fn parse_document(data: String) -> Result(Node, Error) {
  let data = end_line(data)
  use _ <- result.try(reject_anchors_and_aliases(data))
  let options = [
    StrNodeAsBinary(True),
    Schema(Failsafe),
    NodeMods([]),
    KeepDuplicateKeys(True),
    IgnoreUnrecognizedTags(False),
  ]
  case albedo_protect.attempt(fn() { construct(data, options) }) {
    Ok([document]) -> Ok(node(document))
    Ok(_) | Error(_) -> Error(Invalid)
  }
}

/// Tokenize `data` and reject YAML anchors or aliases before value
/// construction.
pub fn reject_anchors_and_aliases(data: String) -> Result(Nil, Error) {
  let data = end_line(data)
  let _started = ensure_all_started(Yamerl)
  let alias = atom.create("yamerl_alias")
  let anchor = atom.create("yamerl_anchor")
  let ok = atom.create("ok")
  let check_token = fn(token: Dynamic) {
    case is_tuple(token) && tuple_size(token) >= 1 {
      False -> ok
      True -> {
        let tag = element(1, token)
        case tag == atom.to_dynamic(alias), tag == atom.to_dynamic(anchor) {
          True, _ -> throw_reason(alias)
          _, True -> throw_reason(anchor)
          False, False -> ok
        }
      }
    }
  }
  case albedo_protect.rescue(fn() { tokenize(data, [TokenFun(check_token)]) }) {
    Ok(_) -> Ok(Nil)
    Error(albedo_protect.Crash(class:, reason:, ..)) ->
      case class == atom.create("throw") {
        True ->
          case
            reason == atom.to_dynamic(alias),
            reason == atom.to_dynamic(anchor)
          {
            True, _ -> Error(AliasesUnsupported)
            _, True -> Error(AnchorsUnsupported)
            False, False -> Error(Invalid)
          }
        False -> Error(Invalid)
      }
  }
}

/// `data` with its last line ended. yamerl never returns, and keeps allocating,
/// when `data` ends in a colon inside `[` or `{`
/// (https://github.com/yakaz/yamerl/issues/71).
fn end_line(data: String) -> String {
  use <- bool.guard(string.ends_with(data, "\n"), data)
  data <> "\n"
}

fn node(value: Dynamic) -> Node {
  case is_list(value) {
    True ->
      case decode.run(value, decode.list(decode.dynamic)) {
        Ok(items) -> Items(list.map(items, node))
        Error(_) -> Other
      }
    False ->
      case is_tuple(value) && tuple_size(value) == 2 {
        True -> Pair(node(element(1, value)), node(element(2, value)))
        False ->
          case decode.run(value, decode.string) {
            Ok(text) -> Text(text)
            Error(_) ->
              case
                value == atom.to_dynamic(atom.create("null"))
                || value == atom.to_dynamic(atom.create("nil"))
              {
                True -> Null
                False -> Other
              }
          }
      }
  }
}

/// `yamerl_parser:string` options, spelled as `{token_fun, Fun}`.
type TokenOption {
  TokenFun(fn(Dynamic) -> Atom)
}

/// `yamerl_constr:string` options, spelled as its `{Name, Value}` tuples.
type ConstructOption {
  StrNodeAsBinary(Bool)
  Schema(YamlSchema)
  NodeMods(List(Dynamic))
  KeepDuplicateKeys(Bool)
  IgnoreUnrecognizedTags(Bool)
}

type Application {
  Yamerl
}

type YamlSchema {
  Failsafe
}

@external(erlang, "application", "ensure_all_started")
fn ensure_all_started(application: Application) -> Dynamic

@external(erlang, "yamerl_parser", "string")
fn tokenize(yaml: String, options: List(TokenOption)) -> Dynamic

@external(erlang, "yamerl_constr", "string")
fn construct(yaml: String, options: List(ConstructOption)) -> List(Dynamic)

@external(erlang, "erlang", "throw")
fn throw_reason(reason: Atom) -> Atom

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_size")
fn tuple_size(value: Dynamic) -> Int

@external(erlang, "erlang", "element")
fn element(position: Int, tuple: Dynamic) -> Dynamic
