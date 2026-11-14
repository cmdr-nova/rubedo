//// Memory context for an explicit workspace-link operation.
//// This reads the memory extension's files without changing workspace links.

import albedo/harness/extensions/memory/files

pub fn summary(workspaces: List(String)) -> String {
  files.linked(workspaces)
}
