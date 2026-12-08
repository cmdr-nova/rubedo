import albedo_process/flag
import gleam/erlang/process

type FlagKey {
  First
  Second
}

pub fn flag_set_is_set_and_clear_test() -> Nil {
  assert !flag.is_set(First)
  assert !flag.clear(First)
  flag.set(First)
  assert flag.is_set(First)
  assert !flag.is_set(Second)
  assert flag.clear(First)
  assert !flag.is_set(First)
  assert !flag.clear(First)
}

pub fn flag_is_isolated_to_the_calling_process_test() -> Nil {
  flag.set(First)
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    let seen = flag.is_set(First)
    flag.set(Second)
    process.send(reply, seen)
  })
  assert process.receive(reply, 5000) == Ok(False)
  assert !flag.is_set(Second)
  let _ = flag.clear(First)
  Nil
}
