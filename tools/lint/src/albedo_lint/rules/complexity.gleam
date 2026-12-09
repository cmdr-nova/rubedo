//// Cyclomatic complexity rules for Gleam functions and modules.
////
//// Function complexity is McCabe cyclomatic complexity (`1 + decision points`),
//// with a cap of `max_function_complexity` (10). Module complexity is the sum
//// of decision points across all functions in the module (so extracting a
//// zero-branch helper does not increase module complexity), with a cap of
//// `max_module_complexity` (100).
////
//// Decision points:
//// - Boolean short-circuit operators `&&` and `||`: +1 each.
//// - `case` expressions:
////   - 0 or 1 clauses: 0 arm cost.
////   - 3+ clauses where every clause is a flat leaf (no guard and 0 internal
////     decision points in its body): +1 arm cost so exhaustive flat sum-type
////     lookups and pure dispatch tables are not penalized for type size.
////   - Otherwise: `clauses - 1` arm cost.
////   - Every clause guard adds +1 plus any decision points inside the guard.
////   - All nested decision points in subjects, guards, clause bodies, closures,
////     blocks, `assert` / `let assert` messages, bit-string sizes, and record
////     updates are included.

import glance
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import glinter/rule

pub const function_rule_name = "albedo_function_complexity"

pub const module_rule_name = "albedo_module_complexity"

const max_function_complexity = 10

const max_module_complexity = 100

pub fn function_rule(severity: rule.Severity) -> rule.Rule {
  rule.module_rule_from_fn(
    name: function_rule_name,
    default_severity: severity,
    run: fn(module, _source) { check_functions(module) },
  )
}

pub fn module_rule(severity: rule.Severity) -> rule.Rule {
  rule.module_rule_from_fn(
    name: module_rule_name,
    default_severity: severity,
    run: fn(module, _source) { check_module(module) },
  )
}

/// Cyclomatic complexity (`1 + decision_points`) of a function body.
pub fn function_complexity(body: List(glance.Statement)) -> Int {
  1 + statements_decisions(body)
}

/// Total decision points across every function in `module`.
pub fn module_complexity(module: glance.Module) -> Int {
  list.fold(module.functions, 0, fn(total, definition) {
    total + statements_decisions(definition.definition.body)
  })
}

fn check_functions(module: glance.Module) -> List(rule.RuleError) {
  list.filter_map(module.functions, fn(definition) {
    let function = definition.definition
    let score = function_complexity(function.body)
    case score > max_function_complexity {
      True ->
        Ok(rule.error(
          message: "Function '"
            <> function.name
            <> "' has cyclomatic complexity "
            <> int.to_string(score)
            <> " (limit "
            <> int.to_string(max_function_complexity)
            <> ")",
          details: "Extract focused helpers or flatten dispatch arms so each function stays at or below complexity "
            <> int.to_string(max_function_complexity)
            <> ".",
          location: function.location,
        ))
      False -> Error(Nil)
    }
  })
}

fn check_module(module: glance.Module) -> List(rule.RuleError) {
  let score = module_complexity(module)
  case score > max_module_complexity {
    True -> [
      rule.error(
        message: "Module has "
          <> int.to_string(score)
          <> " decision points (limit "
          <> int.to_string(max_module_complexity)
          <> ")",
        details: "Split cohesive responsibilities into sibling modules so each module stays at or below "
          <> int.to_string(max_module_complexity)
          <> " decision points.",
        location: glance.Span(0, 0),
      ),
    ]
    False -> []
  }
}

fn statements_decisions(statements: List(glance.Statement)) -> Int {
  list.fold(statements, 0, fn(total, statement) {
    total + statement_decisions(statement)
  })
}

fn statement_decisions(statement: glance.Statement) -> Int {
  case statement {
    glance.Expression(expression) -> expression_decisions(expression)
    glance.Assert(_, expression, message) ->
      expression_decisions(expression) + optional_decisions(message)
    glance.Assignment(kind:, value:, ..) ->
      expression_decisions(value) + assignment_kind_decisions(kind)
    glance.Use(function:, ..) -> expression_decisions(function)
  }
}

fn assignment_kind_decisions(kind: glance.AssignmentKind) -> Int {
  case kind {
    glance.LetAssert(message) -> optional_decisions(message)
    glance.Let -> 0
  }
}

fn optional_decisions(expression: Option(glance.Expression)) -> Int {
  case expression {
    Some(inner) -> expression_decisions(inner)
    None -> 0
  }
}

fn expressions_decisions(expressions: List(glance.Expression)) -> Int {
  list.fold(expressions, 0, fn(total, expression) {
    total + expression_decisions(expression)
  })
}

fn fields_decisions(fields: List(glance.Field(glance.Expression))) -> Int {
  list.fold(fields, 0, fn(total, field) {
    total
    + case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
        expression_decisions(item)
      glance.ShorthandField(..) -> 0
    }
  })
}

fn record_update_decisions(
  fields: List(glance.RecordUpdateField(glance.Expression)),
) -> Int {
  list.fold(fields, 0, fn(total, field) {
    total + optional_decisions(field.item)
  })
}

fn bit_string_decisions(
  segments: List(
    #(glance.Expression, List(glance.BitStringSegmentOption(glance.Expression))),
  ),
) -> Int {
  list.fold(segments, 0, fn(total, segment) {
    let options_cost =
      list.fold(segment.1, 0, fn(acc, option) {
        acc
        + case option {
          glance.SizeValueOption(size) -> expression_decisions(size)
          _ -> 0
        }
      })
    total + expression_decisions(segment.0) + options_cost
  })
}

fn binary_operator_decisions(
  operator: glance.BinaryOperator,
  left: glance.Expression,
  right: glance.Expression,
) -> Int {
  let own = case operator {
    glance.And | glance.Or -> 1
    _ -> 0
  }
  own + expression_decisions(left) + expression_decisions(right)
}

fn case_decisions(
  subjects: List(glance.Expression),
  clauses: List(glance.Clause),
) -> Int {
  let subject_cost = expressions_decisions(subjects)
  let #(all_flat, clause_cost) =
    list.fold(clauses, #(True, 0), fn(state, clause) {
      let #(flat_so_far, total) = state
      let guard_cost = case clause.guard {
        Some(guard) -> 1 + expression_decisions(guard)
        None -> 0
      }
      let body_cost = expression_decisions(clause.body)
      let is_flat = flat_so_far && guard_cost == 0 && body_cost == 0
      #(is_flat, total + guard_cost + body_cost)
    })
  let arm_cost = case list.length(clauses) {
    count if count <= 1 -> 0
    count if count > 2 && all_flat -> 1
    count -> count - 1
  }
  arm_cost + subject_cost + clause_cost
}

fn expression_decisions(expression: glance.Expression) -> Int {
  case expression {
    glance.Int(..)
    | glance.Float(..)
    | glance.String(..)
    | glance.Variable(..) -> 0
    glance.NegateInt(_, value) | glance.NegateBool(_, value) ->
      expression_decisions(value)
    glance.Block(_, body) -> statements_decisions(body)
    glance.Panic(_, message) | glance.Todo(_, message) ->
      optional_decisions(message)
    glance.Tuple(_, elements) -> expressions_decisions(elements)
    glance.List(_, elements, rest) ->
      expressions_decisions(elements) + optional_decisions(rest)
    glance.Fn(body:, ..) -> statements_decisions(body)
    glance.RecordUpdate(record:, fields:, ..) ->
      expression_decisions(record) + record_update_decisions(fields)
    glance.FieldAccess(_, container, _) -> expression_decisions(container)
    glance.Call(_, function, arguments) ->
      expression_decisions(function) + fields_decisions(arguments)
    glance.TupleIndex(_, tuple, _) -> expression_decisions(tuple)
    glance.FnCapture(_, _, function, before, after) ->
      expression_decisions(function)
      + fields_decisions(before)
      + fields_decisions(after)
    glance.BitString(_, segments) -> bit_string_decisions(segments)
    glance.Case(_, subjects, clauses) -> case_decisions(subjects, clauses)
    glance.BinaryOperator(_, operator, left, right) ->
      binary_operator_decisions(operator, left, right)
    glance.Echo(_, value, message) ->
      optional_decisions(value) + optional_decisions(message)
  }
}
