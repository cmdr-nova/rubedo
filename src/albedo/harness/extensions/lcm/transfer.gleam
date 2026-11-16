//// The LCM graph, shared by coding-lcm and persistent-agent, declared once
//// here so inactive folds move whichever strategy wrote them.
////
//// Node and pending ids, the transcript rows each covers, and the provider
//// request that wrote each are numbers the target assigns again. Summaries are prose: the `[LCM summary node #N;
//// rows a..b]` header the model reads is built from the columns at read time.

import albedo/harness/sdk/transfer.{RowId, Shift, Table, Transcript}

const scope = "session IN (SELECT id FROM transfer_scope)"

/// An edge joins two nodes of one session, so its child places it.
const scoped_edges =
  "child IN (SELECT id FROM lcm_compaction_node WHERE session IN (SELECT id FROM transfer_scope))"

pub fn adapter() -> transfer.Adapter {
  let nodes = RowId("lcm_compaction_node")
  transfer.Adapter(
    ..transfer.declare(
      "lcm-memory",
      [
        Table("lcm_compaction_state", 1, scope),
        Table("lcm_compaction_node", 1, scope),
        Table("lcm_compaction_edge", 1, scoped_edges),
        Table("lcm_pending_memory", 1, scope),
      ],
      [],
    ),
    shifts: [
      Shift("lcm_compaction_state", "last_seq", Transcript),
      Shift("lcm_compaction_node", "id", nodes),
      Shift("lcm_compaction_node", "first_seq", Transcript),
      Shift("lcm_compaction_node", "last_seq", Transcript),
      Shift("lcm_compaction_node", "written_by", RowId("provider_requests")),
      Shift("lcm_compaction_edge", "child", nodes),
      Shift("lcm_compaction_edge", "parent", nodes),
      Shift("lcm_pending_memory", "id", RowId("lcm_pending_memory")),
      Shift("lcm_pending_memory", "first_seq", Transcript),
      Shift("lcm_pending_memory", "last_seq", Transcript),
      Shift("lcm_pending_memory", "written_by", RowId("provider_requests")),
    ],
  )
}
