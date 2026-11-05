//// The LCM graph, shared by coding-lcm and persistent-agent, declared once
//// here so inactive folds move whichever strategy wrote them.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

/// An edge joins two nodes of one session, so its child places it.
const scoped_edges =
  "child IN (SELECT id FROM lcm_compaction_node WHERE session IN (SELECT id FROM transfer_scope))"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "lcm-memory",
    [
      Table("lcm_compaction_state", 1, scope, ["sessions", "transcript"]),
      Table("lcm_compaction_node", 1, scope, ["sessions", "transcript"]),
      Table("lcm_compaction_edge", 1, scoped_edges, ["lcm_compaction_node"]),
      Table("lcm_pending_memory", 1, scope, ["sessions", "transcript"]),
    ],
    [],
  )
}
