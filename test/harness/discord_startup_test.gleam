//// Discord readiness and store-close contention require gates inside the real
//// startup callback. HTTP cannot hold supervisor initialization or registration
//// acknowledgment, or prove which owned processes have terminated.

@external(erlang, "albedo_discord_startup_test_support", "run")
fn run() -> Nil

pub fn startup_owns_the_initialized_manager_before_returning_test() -> Nil {
  run()
}
