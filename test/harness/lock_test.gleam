//// The per-key lock's release paths: a busy answer within the wait, release
//// when a holder dies, and release when a run crashes inside a caller that
//// survives. A lost release leaves every later settings write busy.

import albedo/harness/lock
import albedo/harness/sdk/protect
import gleam/dynamic
import gleam/erlang/atom
import gleam/erlang/process

fn granted(value: a) -> dynamic.Dynamic {
  coerce(#(atom.create("ok"), value))
}

fn busy() -> dynamic.Dynamic {
  atom.to_dynamic(atom.create("busy"))
}

pub fn a_dead_holder_releases_and_a_waiter_times_out_test() -> Nil {
  let key = #("lock_test", "holder")
  let entered = process.new_subject()
  let holder =
    process.spawn_unlinked(fn() {
      lock.trans(
        key,
        fn() {
          process.send(entered, Nil)
          process.sleep_forever()
        },
        dynamic.int(1000),
      )
      Nil
    })
  let assert Ok(Nil) = process.receive(entered, 1000)
  assert lock.trans(key, fn() { 1 }, dynamic.int(50)) == busy()
  process.kill(holder)
  assert lock.trans(key, fn() { 2 }, dynamic.int(1000)) == granted(2)
}

pub fn a_crashed_run_releases_test() -> Nil {
  let key = #("lock_test", "crash")
  let assert Error(_) =
    protect.attempt(fn() {
      lock.trans(key, fn() { panic as "inside the lock" }, dynamic.int(1000))
    })
  assert lock.trans(key, fn() { 3 }, dynamic.int(50)) == granted(3)
}

pub fn a_waiter_that_gave_up_does_not_take_the_lock_test() -> Nil {
  let key = #("lock_test", "cancel")
  let entered = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    lock.trans(
      key,
      fn() {
        process.send(entered, release)
        process.receive(release, 5000)
      },
      dynamic.int(1000),
    )
    Nil
  })
  let assert Ok(release) = process.receive(entered, 1000)
  assert lock.trans(key, fn() { 4 }, dynamic.int(20)) == busy()
  process.send(release, Nil)
  // The cancelled waiter left the queue, so this caller is next.
  assert lock.trans(key, fn() { 5 }, dynamic.int(1000)) == granted(5)
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> dynamic.Dynamic
