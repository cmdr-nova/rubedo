//// The per-key lock's release paths: a busy answer within the wait, release
//// when a holder dies, and release when a run crashes inside a caller that
//// survives. A lost release leaves every later holder of the key waiting.

import albedo_process/lock
import albedo_protect
import gleam/erlang/process

pub fn a_dead_holder_releases_and_a_waiter_times_out_test() -> Nil {
  let key = #("lock_test", "holder")
  let entered = process.new_subject()
  let holder =
    process.spawn_unlinked(fn() {
      let _ =
        lock.hold(key, lock.Within(1000), fn() {
          process.send(entered, Nil)
          process.sleep_forever()
        })
      Nil
    })
  let assert Ok(Nil) = process.receive(entered, 10_000)
  assert lock.hold(key, lock.Within(50), fn() { 1 }) == Error(Nil)
  process.kill(holder)
  assert lock.hold(key, lock.Within(1000), fn() { 2 }) == Ok(2)
}

pub fn a_crashed_run_releases_test() -> Nil {
  let key = #("lock_test", "crash")
  let assert Error(_) =
    albedo_protect.attempt(fn() {
      lock.hold(key, lock.Forever, fn() { panic as "inside the lock" })
    })
  assert lock.hold(key, lock.Within(50), fn() { 3 }) == Ok(3)
}

pub fn a_waiter_that_gave_up_does_not_take_the_lock_test() -> Nil {
  let key = #("lock_test", "cancel")
  let entered = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      lock.hold(key, lock.Within(1000), fn() {
        process.send(entered, release)
        process.receive(release, 5000)
      })
    Nil
  })
  let assert Ok(release) = process.receive(entered, 10_000)
  assert lock.hold(key, lock.Within(20), fn() { 4 }) == Error(Nil)
  process.send(release, Nil)
  // The cancelled waiter left the queue, so this caller is next.
  assert lock.hold(key, lock.Within(1000), fn() { 5 }) == Ok(5)
}
