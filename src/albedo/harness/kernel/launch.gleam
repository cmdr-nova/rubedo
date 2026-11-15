//// Fresh local launch policy. Native owners report adoption only after the
//// kernel socket accepts a connection, and retain checked process cleanup.

import albedo/harness/sdk/getenv
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

/// Missing means cleanup confirmed loss or the custodian has already stopped.
/// Unconfirmed must fail the open instead of starting a second kernel.
pub type Adoption {
  Ready
  Missing
  Unconfirmed
}

/// A spare is single use. A fallback tree must bypass the current-tree zygote,
/// while an explicitly reserved spare still takes the adoption path.
pub fn start(
  fallback: Bool,
  spare: Option(spare),
  fork: fn() -> Adoption,
  adopt: fn(spare) -> Adoption,
  cold: fn() -> Int,
) -> Int {
  case spare {
    Some(spare) ->
      case adopt(spare) {
        Ready -> 0
        Missing -> cold()
        Unconfirmed -> 3
      }
    None if fallback -> cold()
    None ->
      case fork() {
        Ready -> 0
        Missing -> cold()
        Unconfirmed -> 3
      }
  }
}

/// Whether spares fork from the daemon's zygote (`albedo_zygote.py`): on
/// Linux unless `ALBEDO_KERNEL_ZYGOTE=0`, elsewhere only with `=1`.
pub fn zygote_enabled() -> Bool {
  case getenv.lookup("ALBEDO_KERNEL_ZYGOTE") {
    Some("0") -> False
    Some("1") -> True
    _ -> os_type() == #(atom.create("unix"), atom.create("linux"))
  }
}

/// What a spare's first line says.
pub type Readiness {
  /// Imports are done. The line names the bundle and the spare's pid,
  /// above 1, and is the spare's checked identity.
  Imported(fields: Dynamic)
  /// A zygote whose bundle changed refuses the fork and exits.
  Stale
  Invalid
}

pub fn readiness(line: BitArray) -> Readiness {
  let imported = {
    use _ <- decode.field("ready", decode.string)
    use pid <- decode.field("pid", decode.int)
    use fields <- decode.then(decode.dynamic)
    case pid > 1 {
      True -> decode.success(Imported(fields))
      False -> decode.failure(Invalid, "pid")
    }
  }
  let stale =
    decode.field("stale", decode.dynamic, fn(_) { decode.success(Stale) })
  json.parse_bits(line, decode.one_of(imported, [stale]))
  |> result.unwrap(Invalid)
}

@external(erlang, "os", "type")
fn os_type() -> #(Atom, Atom)
