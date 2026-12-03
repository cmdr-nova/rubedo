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
    glance.BitString(_, segments) ->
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
