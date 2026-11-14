//// The environment variables that may hold an API key for an endpoint, as
//// the installed `KeyEnvironmentPlugin` contributions name them. The runtime
//// composes one value from its declared extensions and passes it to every
//// caller that discovers environment key accounts. Nothing reads it from
//// process-wide state.

import gleam/list

pub opaque type KeyEnvironment {
  KeyEnvironment(lookups: List(fn(String, String) -> List(String)))
}

/// Ask every lookup, in order. Each is called as `lookup(home, endpoint)`.
pub fn new(
  lookups: List(fn(String, String) -> List(String)),
) -> KeyEnvironment {
  KeyEnvironment(lookups)
}

/// No lookups. Discovery then finds only the variables that a provider or a
/// saved profile names itself. Use it only where no key account store that
/// relies on catalog lookups is read.
pub fn empty() -> KeyEnvironment {
  KeyEnvironment([])
}

/// The variables every lookup names for `endpoint` under `home`, in lookup
/// order. Callers deduplicate.
pub fn names(
  environment: KeyEnvironment,
  home: String,
  endpoint: String,
) -> List(String) {
  list.flat_map(environment.lookups, fn(lookup) { lookup(home, endpoint) })
}
