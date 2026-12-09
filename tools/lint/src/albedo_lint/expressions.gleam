//// Every expression in a module, for rules that match an expression wherever
//// it appears. glinter's expression visitors skip some positions (`assert`
//// and `let assert` messages, bit array size options, and constant values),
//// so a rule built on them misses a call or reference written there.

import glance
import gleam/list
import gleam/option.{type Option, None, Some}

/// Every expression in the module: function bodies and constant values,
/// including positions glinter's expression visitors skip, such as `assert`
/// and `let assert` messages and bit array size options.
pub fn in_module(module: glance.Module) -> List(glance.Expression) {
  list.append(
    list.flat_map(module.functions, fn(definition) {
      in_body(definition.definition.body)
    }),
    list.flat_map(module.constants, fn(definition) {
      within(definition.definition.value)
    }),
  )
}

/// Every unqualified import and qualified reference (`qualifier.member`) to
/// `target_module.member` in `module`, resolving import aliases and the
/// `default_qualifier`.
///
/// Every `qualifier.member` naming an import counts, even when a local shares
/// the qualifier: Gleam falls back to the module when the local's type has no
/// such field, and the lint has no types to tell the two apart.
pub fn member_references(
  module: glance.Module,
  target_module: String,
  default_qualifier: String,
  member: String,
) -> List(glance.Span) {
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == target_module {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case value.name == member {
              True -> Ok(imported.location)
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  let qualifiers =
    list.filter_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == target_module, imported.alias {
        True, Some(glance.Named(alias)) -> Ok(alias)
        True, None -> Ok(default_qualifier)
        _, _ -> Error(Nil)
      }
    })
  let qualified = case qualifiers {
    [] -> []
    _ ->
      list.filter_map(in_module(module), fn(expression) {
        case expression {
          glance.FieldAccess(span, glance.Variable(_, qualifier), function)
            if function == member
          ->
            case list.contains(qualifiers, qualifier) {
              True -> Ok(span)
              False -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
  }
  list.append(unqualified, qualified)
}

/// Every expression in a list of statements.
pub fn in_body(body: List(glance.Statement)) -> List(glance.Expression) {
  list.flat_map(body, fn(statement) {
    case statement {
      glance.Expression(expression) -> within(expression)
      glance.Assert(_, expression, message) ->
        list.append(within(expression), optional(message))
      glance.Assignment(kind:, value:, ..) ->
        list.append(within(value), case kind {
          glance.LetAssert(message) -> optional(message)
          glance.Let -> []
        })
      glance.Use(function:, ..) -> within(function)
    }
  })
}

fn optional(expression: Option(glance.Expression)) -> List(glance.Expression) {
  case expression {
    Some(expression) -> within(expression)
    None -> []
  }
}

fn field_expressions(
  fields: List(glance.Field(glance.Expression)),
) -> List(glance.Expression) {
  list.flat_map(fields, fn(field) {
    case field {
      glance.LabelledField(item:, ..) -> within(item)
      glance.UnlabelledField(item) -> within(item)
      glance.ShorthandField(..) -> []
    }
  })
}

/// `expression` and every expression inside it.
pub fn within(expression: glance.Expression) -> List(glance.Expression) {
  let inner = case expression {
    glance.Int(..)
    | glance.Float(..)
    | glance.String(..)
    | glance.Variable(..) -> []
    glance.NegateInt(_, value) -> within(value)
    glance.NegateBool(_, value) -> within(value)
    glance.Block(_, body) -> in_body(body)
    glance.Panic(_, message) -> optional(message)
    glance.Todo(_, message) -> optional(message)
    glance.Tuple(_, elements) -> list.flat_map(elements, within)
    glance.List(_, elements, rest) ->
      list.append(list.flat_map(elements, within), optional(rest))
    glance.Fn(body:, ..) -> in_body(body)
    glance.RecordUpdate(record:, fields:, ..) ->
      list.append(
        within(record),
        list.flat_map(fields, fn(field) { optional(field.item) }),
      )
    glance.FieldAccess(_, container, _) -> within(container)
    glance.Call(_, function, arguments) ->
      list.append(within(function), field_expressions(arguments))
    glance.TupleIndex(_, tuple, _) -> within(tuple)
    glance.FnCapture(_, _, function, before, after) ->
      list.append(
        within(function),
        field_expressions(list.append(before, after)),
      )
    glance.BitString(_, segments) -> bit_string_expressions(segments)
    glance.Case(_, subjects, clauses) ->
      list.append(
        list.flat_map(subjects, within),
        list.flat_map(clauses, fn(clause) {
          list.append(optional(clause.guard), within(clause.body))
        }),
      )
    glance.BinaryOperator(_, _, left, right) ->
      list.append(within(left), within(right))
    glance.Echo(_, value, message) ->
      list.append(optional(value), optional(message))
  }
  [expression, ..inner]
}

fn bit_string_expressions(
  segments: List(
    #(glance.Expression, List(glance.BitStringSegmentOption(glance.Expression))),
  ),
) -> List(glance.Expression) {
  list.flat_map(segments, fn(segment) {
    list.append(
      within(segment.0),
      list.flat_map(segment.1, fn(option) {
        case option {
          glance.SizeValueOption(size) -> within(size)
          _ -> []
        }
      }),
    )
  })
}

/// Visit each bit-string value before its size expressions, in source order.
pub fn fold_bit_string(
  segments: List(
    #(glance.Expression, List(glance.BitStringSegmentOption(glance.Expression))),
  ),
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  list.fold(segments, acc, fn(acc, segment) {
    let acc = visit(segment.0, acc)
    list.fold(segment.1, acc, fn(acc, option) {
      case option {
        glance.SizeValueOption(size) -> visit(size, acc)
        _ -> acc
      }
    })
  })
}
