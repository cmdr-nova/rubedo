import albedo_process/local
import albedo_protect
import gleam/erlang/process
import gleam/option.{None, Some}

type Slot {
  Value
  Missing
}

fn slot_key(slot: Slot) -> local.Key(Slot, String) {
  local.key("albedo_process/local_test", slot)
}

pub fn local_get_put_take_and_with_value_test() -> Nil {
  let key = slot_key(Value)
  let _ = local.take(key)
  assert local.get(key) == None

  local.put(key, "outer")
  assert local.get(key) == Some("outer")

  let inner =
    local.with_value(key, "inner", fn() {
      assert local.get(key) == Some("inner")
      "done"
    })
  assert inner == "done"
  assert local.get(key) == Some("outer")

  let _ =
    albedo_protect.attempt(fn() {
      local.with_value(key, "crash", fn() { panic as "restore on crash" })
    })
  assert local.get(key) == Some("outer")
  assert local.take(key) == Some("outer")
  assert local.get(key) == None
  assert local.take(key) == None
}

pub fn local_peek_reads_present_absent_and_exited_process_test() -> Nil {
  let value_key = slot_key(Value)
  let missing_key = slot_key(Missing)
  let ready = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      local.put(value_key, "from_worker")
      process.send(ready, stop)
      let _ = process.receive(stop, 5000)
      Nil
    })
  let assert Ok(stop) = process.receive(ready, 5000)
  assert local.peek(worker, value_key) == Some("from_worker")
  assert local.peek(worker, missing_key) == None

  let monitor = process.monitor(worker)
  process.send(stop, Nil)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) = down
  assert local.peek(worker, value_key) == None
}
