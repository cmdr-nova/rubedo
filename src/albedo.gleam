import albedo/daemon/server as daemon
import albedo/daemon/standby_handover
import albedo/daemon/storage_cli
import albedo/harness/sdk/getenv
import albedo_clock
import gleam/int
import gleam/option.{None, Some}

pub fn main() -> Nil {
  case storage_cli.arguments() {
    [] -> {
      // A standby applies the CLI's environment at its handover, so the scale
      // is read after it.
      standby_handover.wait()
      test_time_scale()
      daemon.main()
    }
    arguments -> {
      test_time_scale()
      storage_cli.main(arguments)
    }
  }
}

/// A test daemon runs its timers `ALBEDO_TEST_TIME_SCALE` times faster
/// (robot-docs/runtime.md, "Clocks").
fn test_time_scale() -> Nil {
  case getenv.lookup("ALBEDO_TEST_TIME_SCALE") {
    Some(text) ->
      case int.parse(text) {
        Ok(scale) -> albedo_clock.set_scale(scale)
        Error(Nil) -> Nil
      }
    None -> Nil
  }
}
