import albedo/clock
import gleam/int
import gleam/io

/// Returns the callback's result, logging its elapsed time when boot timing is enabled.
pub fn measure(stage: String, run: fn() -> a) -> a {
  case env("ALBEDO_BOOT_TIMING") {
    "1" -> {
      let began = clock.monotonic_ms()
      let value = run()
      finished(stage, began)
      value
    }
    _ -> run()
  }
}

/// Logs a boot stage's elapsed time when boot timing is enabled.
pub fn finished(stage: String, began: Int) -> Nil {
  case env("ALBEDO_BOOT_TIMING") {
    "1" ->
      io.println(
        "startup timing: "
        <> stage
        <> " "
        <> int.to_string(clock.monotonic_ms() - began)
        <> " ms at "
        <> int.to_string(clock.system_ms()),
      )
    _ -> Nil
  }
}

@external(erlang, "albedo_daemon", "env")
fn env(name: String) -> String
