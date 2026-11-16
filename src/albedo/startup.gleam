import albedo/harness/sdk/getenv
import albedo_clock
import gleam/int
import gleam/io
import gleam/option.{Some}

/// Returns the callback's result, logging its elapsed time when boot timing is enabled.
pub fn measure(stage: String, run: fn() -> a) -> a {
  case getenv.lookup("ALBEDO_BOOT_TIMING") {
    Some("1") -> {
      let began = albedo_clock.monotonic_ms()
      let value = run()
      finished(stage, began)
      value
    }
    _ -> run()
  }
}

/// Logs a boot stage's elapsed time when boot timing is enabled.
pub fn finished(stage: String, began: Int) -> Nil {
  case getenv.lookup("ALBEDO_BOOT_TIMING") {
    Some("1") ->
      io.println(
        "startup timing: "
        <> stage
        <> " "
        <> int.to_string(albedo_clock.monotonic_ms() - began)
        <> " ms at "
        <> int.to_string(albedo_clock.system_ms()),
      )
    _ -> Nil
  }
}
