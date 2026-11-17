//// The `selection` capability: the daemon's saved extension selection as
//// an extension may read and change it. The host builds it from the core
//// selection (`albedo/harness/extension/selection`), which owns
//// `extensions.json` and each session's choices; an extension never reads
//// those itself.

pub type Selection {
  Selection(
    /// Whether the named extension runs for sessions that make no choice of
    /// their own: the built-in defaults with the user's global choices
    /// applied, which is what mounts an extension's service. An unreadable
    /// `extensions.json` keeps the built-in defaults.
    enabled_by_default: fn(String) -> Bool,
    /// The models whose context cap the user raised for every session.
    raised_caps: fn() -> List(String),
    /// Raises (`True`) or restores (`False`) a model's context cap for every
    /// session.
    raise_cap: fn(String, Bool) -> Result(Nil, String),
  )
}
