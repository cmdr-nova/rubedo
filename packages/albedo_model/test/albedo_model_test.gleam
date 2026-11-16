//// Every provider maps a session's effort onto the levels its catalog lists
//// through `nearest_effort`, so its stepping rule is checked here once.

import albedo_model.{High, Low, Max, Medium, Minimal, NoReasoning, XHigh}
import gleam/option.{None, Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn an_effort_steps_down_before_it_steps_up_test() -> Nil {
  assert albedo_model.nearest_effort(High, [Low, High, Max]) == Some(High)
  assert albedo_model.nearest_effort(XHigh, [Low, Medium, Max]) == Some(Medium)
  assert albedo_model.nearest_effort(Minimal, [High, Medium]) == Some(Medium)
  assert albedo_model.nearest_effort(Medium, []) == None
}

pub fn stepping_down_never_turns_reasoning_off_test() -> Nil {
  assert albedo_model.nearest_effort(Low, [NoReasoning, High]) == Some(High)
  assert albedo_model.nearest_effort(NoReasoning, [NoReasoning, Low])
    == Some(NoReasoning)
  assert albedo_model.nearest_effort(NoReasoning, [Low, High]) == Some(Low)
}

pub fn a_parsed_effort_list_is_unique_and_lowest_first_test() -> Nil {
  assert albedo_model.parse_efforts(["max", "low", "none", "bogus", "low"])
    == [NoReasoning, Low, Max]
}
