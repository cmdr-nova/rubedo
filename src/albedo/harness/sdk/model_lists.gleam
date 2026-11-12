//// Model lists the provider catalogs fetch, cached by the host so no catalog
//// keeps a cache of its own (robot-docs/models.md, "model lists").

/// The ids to show for a remote list: the saved one at once, refetched in the
/// background once 5 minutes old; the first fetch, waited on for at most 8s;
/// or `fallback` while neither exists. `key` is hashed, never stored.
@external(erlang, "albedo_model_lists", "ids")
pub fn ids(
  owner: String,
  key: String,
  fetch: fn() -> Result(List(String), String),
  fallback: List(String),
) -> List(String)

/// Fetches now and waits for the answer, which is saved like any other.
@external(erlang, "albedo_model_lists", "refetch")
pub fn refetch(
  owner: String,
  key: String,
  fetch: fn() -> Result(List(String), String),
) -> Result(List(String), String)

/// The list last fetched for `owner` and `key`, without reaching the network.
@external(erlang, "albedo_model_lists", "saved")
pub fn saved(owner: String, key: String) -> Result(List(String), Nil)

/// How long `ids` waits on a first fetch, in milliseconds (8 s, scaled by
/// ALBEDO_TEST_TIME_SCALE).
@external(erlang, "albedo_model_lists", "first_wait")
pub fn first_wait_ms() -> Int

/// Whether `ids` answers without waiting on a first fetch: a list was saved,
/// or a recent answer is known.
@external(erlang, "albedo_model_lists", "ready")
pub fn ready(owner: String, key: String) -> Bool
