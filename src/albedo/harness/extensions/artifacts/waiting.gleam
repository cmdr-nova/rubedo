//// Tabs open on an artifact's `latest/` address hold a request open until the
//// agent saves a newer version; saving or deleting the artifact wakes them.

pub type Listening

/// Registers the caller as waiting on an artifact. Listen before reading the
/// version, so a save in between is in that read or wakes the wait.
@external(erlang, "albedo_artifacts", "listen")
pub fn listen(artifact: String) -> Listening

/// Waits for a wake or `timeout` milliseconds, then stops listening.
@external(erlang, "albedo_artifacts", "wait")
pub fn wait(artifact: String, listening: Listening, timeout: Int) -> Nil

/// Wakes every tab waiting on an artifact: a version was saved or it was deleted.
@external(erlang, "albedo_artifacts", "changed")
pub fn changed(artifact: String) -> Nil
