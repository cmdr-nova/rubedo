//// Fresh local launch policy. Native owners report adoption only after the
//// kernel socket accepts a connection, and retain checked process cleanup.

import gleam/option.{type Option, None, Some}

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
