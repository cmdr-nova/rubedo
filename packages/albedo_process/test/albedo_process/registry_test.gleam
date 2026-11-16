//// A caller outside a closure's owner must always get an answer: `missing`
//// for no closure or one of another arity, `crashed` when it raises.

import albedo_process/registry
import gleam/erlang/atom

pub fn call_answers_missing_crashed_or_the_result_test() -> Nil {
  let closures = registry.new(atom.create("albedo_process_registry_call_test"))
  let call = fn(key) {
    registry.call_with(closures, key, 2, missing: -1, crashed: -2)
  }
  let assert -1 = call("absent")
  registry.register(closures, "double", fn(n) { n * 2 })
  let assert 4 = call("double")
  registry.register(closures, "raises", fn(n) {
    case n {
      2 -> panic as "raised on purpose"
      _ -> n
    }
  })
  let assert -2 = call("raises")
  registry.forget(closures, "double")
  let assert -1 = call("double")
  Nil
}

pub fn call_refuses_a_closure_of_another_arity_test() -> Nil {
  let name = atom.create("albedo_process_registry_arity_test")
  registry.register(registry.new(name), "key", fn() { 1 })
  let assert -1 =
    registry.call_with(registry.new(name), "key", 2, missing: -1, crashed: -2)
  let assert 1 =
    registry.call(registry.new(name), "key", missing: -1, crashed: -2)
  Nil
}
