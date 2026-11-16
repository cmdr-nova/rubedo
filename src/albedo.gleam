import albedo/daemon/server as daemon
import albedo/daemon/standby_handover
import albedo/daemon/storage_cli

pub fn main() -> Nil {
  case storage_cli.arguments() {
    [] -> {
      standby_handover.wait()
      daemon.main()
    }
    arguments -> storage_cli.main(arguments)
  }
}
