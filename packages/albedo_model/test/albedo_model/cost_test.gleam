// The transport reads no field of a specific provider: a route gives its
// reducer a reader, and only the convention of compatible endpoints is shared
// here. The readers of the provider routes are tested in albedo, in
// test/harness/provider_cost_test.gleam.
import albedo_model as types
import albedo_model/cost
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

fn frame(text: String) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

/// A compatible endpoint names its charge in its usage object, and the
/// Responses route keeps its usage under `response`. A price can arrive as a
/// whole number of nano units or as a decimal.
pub fn a_gateways_charge_is_read_from_either_usage_shape_test() -> Nil {
  assert cost.gateway(frame(
      "{\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2,\"cost\":0.25}}",
    ))
    == Some(types.Cost(
      charged_usd: Some(0.25),
      counted_usd: None,
      listed_usd: None,
    ))
  assert cost.gateway(frame(
      "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"cost\":0.5}}}",
    ))
    == Some(types.Cost(
      charged_usd: Some(0.5),
      counted_usd: None,
      listed_usd: None,
    ))
  let numbers = frame("{\"units\":420000,\"dollars\":0.25}")
  assert cost.number_at(numbers, ["units"]) == Some(420_000.0)
  assert cost.number_at(numbers, ["dollars"]) == Some(0.25)
  assert cost.number_at(numbers, ["missing"]) == None
  // A zero names no charge, and a frame with no usage names no price. A figure
  // that a route keeps deeper in the same object is not `cost`.
  assert cost.gateway(frame("{\"usage\":{\"cost\":0}}")) == None
  assert cost.gateway(frame("{}")) == None
  assert cost.gateway(frame("{\"usage\":{\"opencode\":{\"allowance\":0.25}}}"))
    == None
  assert cost.in_usage(
      frame("{\"usage\":{\"opencode\":{\"allowance\":0.25}}}"),
      ["opencode", "allowance"],
    )
    == Some(0.25)
}

/// A client shows the charged amount first, then the counted amount, then the
/// list price. A total adds each statement only to its own.
pub fn the_amount_is_the_first_figure_and_totals_add_like_to_like_test() -> Nil {
  assert cost.amount(types.Cost(Some(0.25), Some(0.5), Some(0.75)))
    == Some(#(cost.Charged, 0.25))
  assert cost.amount(types.Cost(None, Some(0.5), Some(0.75)))
    == Some(#(cost.Counted, 0.5))
  assert cost.amount(types.Cost(None, None, Some(0.75)))
    == Some(#(cost.Listed, 0.75))
  assert cost.amount(cost.no_cost) == None
  let first =
    types.Cost(
      charged_usd: Some(0.25),
      counted_usd: Some(0.5),
      listed_usd: None,
    )
  let second =
    types.Cost(
      charged_usd: None,
      counted_usd: Some(0.125),
      listed_usd: Some(1.0),
    )
  assert cost.add_cost(first, second)
    == types.Cost(
      charged_usd: Some(0.25),
      counted_usd: Some(0.625),
      listed_usd: Some(1.0),
    )
  assert cost.add_cost(cost.no_cost, second) == second
}
