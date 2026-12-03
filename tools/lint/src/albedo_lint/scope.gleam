//// Lexical variable scope tracking across Gleam AST nodes.
////
//// Rules that inspect qualified `module.member` field accesses use this walker
//// to know which variable names are locally bound at each expression, so a
//// parameter or pattern variable sharing an import's qualifier name is not
//// confused with the imported module.

import albedo_lint/capabilities
import glance
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import glinter/rule

/// Walk `module`'s functions and constants, calling `on_expression` on every
/// expression together with the set of local variable names in scope there.
pub fn visit_expressions(
  module: glance.Module,
  on_expression: fn(glance.Expression, glance.Span, Set(String)) ->
    List(rule.RuleError),
) -> List(rule.RuleError) {
  let in_functions =
    list.flat_map(module.functions, fn(definition) {
      let function = definition.definition
      let bound =
        list.fold(function.parameters, set.new(), fn(acc, parameter) {
          bind_assignment_name(acc, parameter.name)
        })
      visit_statements(function.body, bound, on_expression)
    })
  let in_constants =
    list.flat_map(module.constants, fn(definition) {
      visit_expression(definition.definition.value, set.new(), on_expression)
    })
  list.append(in_functions, in_constants)
}

fn visit_statements(
  statements: List(glance.Statement),
  bound: Set(String),
  on_expression: fn(glance.Expression, glance.Span, Set(String)) ->
    List(rule.RuleError),
) -> List(rule.RuleError) {
  let #(groups, _) =
    list.fold(statements, #([], bound), fn(state, statement) {
      let #(errors, bound) = state
      let #(more, next_bound) = case statement {
        glance.Expression(expression) -> #(
          visit_expression(expression, bound, on_expression),
          bound,
        )
        glance.Assert(_, expression, message) -> #(
          list.append(
            visit_expression(expression, bound, on_expression),
            visit_optional(message, bound, on_expression),
          ),
          bound,
        )
        glance.Assignment(kind:, pattern:, value:, ..) -> {
          let value_errors = visit_expression(value, bound, on_expression)
          let message_errors = case kind {
            glance.Let -> []
            glance.LetAssert(message) ->
              visit_optional(message, bound, on_expression)
          }
          #(
            list.append(value_errors, message_errors),
            bind_pattern(bound, pattern),
          )
        }
        glance.Use(patterns:, function:, ..) -> {
          let fn_errors = visit_expression(function, bound, on_expression)
          let next_bound =
            list.fold(patterns, bound, fn(acc, item) {
              bind_pattern(acc, item.pattern)
            })
          #(fn_errors, next_bound)
        }
      }
      #([more, ..errors], next_bound)
    })
  list.reverse(groups) |> list.flatten
}

fn visit_expression(
  expression: glance.Expression,
  bound: Set(String),
  on_expression: fn(glance.Expression, glance.Span, Set(String)) ->
    List(rule.RuleError),
) -> List(rule.RuleError) {
  let own = on_expression(expression, expression.location, bound)
  let children = case expression {
    glance.Int(..)
    | glance.Float(..)
    | glance.String(..)
    | glance.Variable(..) -> []
    glance.NegateInt(_, inner) | glance.NegateBool(_, inner) ->
      visit_expression(inner, bound, on_expression)
    glance.Block(_, statements) ->
      visit_statements(statements, bound, on_expression)
    glance.Panic(_, message) | glance.Todo(_, message) ->
      visit_optional(message, bound, on_expression)
    glance.Echo(_, value, message) ->
      list.append(
        visit_optional(value, bound, on_expression),
        visit_optional(message, bound, on_expression),
      )
    glance.Tuple(_, elements) ->
      list.flat_map(elements, visit_expression(_, bound, on_expression))
    glance.List(_, elements, rest) ->
      list.append(
        list.flat_map(elements, visit_expression(_, bound, on_expression)),
        visit_optional(rest, bound, on_expression),
      )
    glance.Fn(_, arguments, _, body) -> {
      let fn_bound =
        list.fold(arguments, bound, fn(acc, parameter) {
          bind_assignment_name(acc, parameter.name)
        })
      visit_statements(body, fn_bound, on_expression)
    }
    glance.RecordUpdate(_, _, _, record, fields) ->
      list.append(
        visit_expression(record, bound, on_expression),
        list.flat_map(fields, fn(field) {
          visit_optional(field.item, bound, on_expression)
        }),
      )
    glance.FieldAccess(_, container, _) ->
      visit_expression(container, bound, on_expression)
    glance.Call(_, function, arguments) ->
      list.append(
        visit_expression(function, bound, on_expression),
        visit_fields(arguments, bound, on_expression),
      )
    glance.TupleIndex(_, tuple, _) ->
      visit_expression(tuple, bound, on_expression)
    glance.FnCapture(_, _, function, before, after) ->
      list.flatten([
        visit_expression(function, bound, on_expression),
        visit_fields(before, bound, on_expression),
        visit_fields(after, bound, on_expression),
      ])
    glance.BitString(_, segments) ->
      list.flat_map(segments, fn(segment) {
        list.append(
          visit_expression(segment.0, bound, on_expression),
          list.flat_map(segment.1, fn(option) {
            case option {
              glance.SizeValueOption(size) ->
                visit_expression(size, bound, on_expression)
              _ -> []
            }
          }),
        )
      })
    glance.Case(_, subjects, clauses) ->
      list.append(
        list.flat_map(subjects, visit_expression(_, bound, on_expression)),
        list.flat_map(clauses, fn(clause) {
          let clause_bound =
            list.fold(list.flatten(clause.patterns), bound, bind_pattern)
          list.append(
            visit_optional(clause.guard, clause_bound, on_expression),
            visit_expression(clause.body, clause_bound, on_expression),
          )
        }),
      )
    glance.BinaryOperator(_, _, left, right) ->
      list.append(
        visit_expression(left, bound, on_expression),
        visit_expression(right, bound, on_expression),
      )
  }
  list.append(own, children)
}

fn visit_optional(
  expression: Option(glance.Expression),
  bound: Set(String),
  on_expression: fn(glance.Expression, glance.Span, Set(String)) ->
    List(rule.RuleError),
) -> List(rule.RuleError) {
  case expression {
    Some(inner) -> visit_expression(inner, bound, on_expression)
    None -> []
  }
}

fn visit_fields(
  fields: List(glance.Field(glance.Expression)),
  bound: Set(String),
  on_expression: fn(glance.Expression, glance.Span, Set(String)) ->
    List(rule.RuleError),
) -> List(rule.RuleError) {
  list.flat_map(fields, fn(field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
        visit_expression(item, bound, on_expression)
      glance.ShorthandField(..) -> []
    }
  })
}

fn bind_assignment_name(
  bound: Set(String),
  name: glance.AssignmentName,
) -> Set(String) {
  case name {
    glance.Named(identifier) -> set.insert(bound, identifier)
    glance.Discarded(_) -> bound
  }
}

fn bind_pattern(bound: Set(String), pattern: glance.Pattern) -> Set(String) {
  list.fold(capabilities.bound(pattern), bound, set.insert)
}
