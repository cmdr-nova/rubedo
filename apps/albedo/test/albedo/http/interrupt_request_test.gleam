//// What an interrupt body asks to stop. Only an empty body reaches the
//// queued inputs a caller never saw; a body that names a run but no input
//// order must cancel no waiting input.

import albedo/http/http_api.{Current, Observed}
import gleam/http
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}

fn interrupt(
  fields: List(#(String, json.Json)),
) -> Result(http_api.Interrupt, Nil) {
  request.new()
  |> request.set_method(http.Post)
  |> request.set_header("content-type", "application/json")
  |> request.set_body(<<json.to_string(json.object(fields)):utf8>>)
  |> http_api.interrupt
  |> option.from_result
  |> option.to_result(Nil)
}

pub fn every_body_shape_stops_what_it_names_test() -> Nil {
  let runs = [
    #([], None),
    #([#("run_id", json.null())], Some(None)),
    #([#("run_id", json.string("run-1"))], Some(Some("run-1"))),
  ]
  let orders = [
    #([], None),
    #([#("through_input_order", json.int(7))], Some(7)),
  ]
  use #(run_fields, run) <- list.each(runs)
  use #(order_fields, order) <- list.each(orders)
  let expected = case run, order {
    None, None -> Current
    Some(run), None -> Observed(run, 0)
    run, Some(order) -> Observed(option.flatten(run), order)
  }
  assert interrupt(list.append(run_fields, order_fields)) == Ok(expected)
}

pub fn an_input_order_outside_its_range_is_refused_test() -> Nil {
  assert interrupt([#("through_input_order", json.int(-1))]) == Error(Nil)
  assert interrupt([#("through_input_order", json.int(9_007_199_254_740_992))])
    == Error(Nil)
}
