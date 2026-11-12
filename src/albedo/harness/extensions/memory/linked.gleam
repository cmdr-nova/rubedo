//// Memory context for an explicit workspace-link operation.
//// This reads the memory extension's files without changing workspace links.

@external(erlang, "albedo_memory", "linked")
pub fn summary(workspaces: List(String)) -> String
