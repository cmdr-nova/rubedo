import albedo/daemon/server as daemon
import albedo/daemon/storage_cli

pub fn main() -> Nil {
  case storage_cli.arguments() {
    [] -> {
      standby()
      daemon.main()
    }
    arguments -> storage_cli.main(arguments)
  }
}

/// Returns at once, or, in a standby VM, once a CLI has handed it a home.
@external(erlang, "albedo_standby", "wait")
fn standby() -> Nil
