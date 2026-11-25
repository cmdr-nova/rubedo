//// The LCM graph, shared by coding-lcm and persistent-agent, declared once
//// here so inactive folds move whichever strategy wrote them.
////
//// Node and pending ids, the transcript rows each covers, and the provider
//// request that wrote each are numbers the target assigns again. Summaries are prose: the `[LCM summary node #N;
//// rows a..b]` header the model reads is built from the columns at read time.

import albedo_ext_lcm/generated/sql/transfer_sql
import albedo_sdk/transfer.{RowId, Shift, Table, Transcript}

/// An edge joins two nodes of one session, so its child places it.
pub fn adapter() -> transfer.Adapter {
  let nodes = RowId("lcm_compaction_node")
  transfer.Adapter(
    ..transfer.declare(
      "lcm-memory",
      [
        Table("lcm_compaction_state", 1, transfer.session_scope),
        Table("lcm_compaction_node", 1, transfer.session_scope),
        Table("lcm_compaction_edge", 1, transfer_sql.edge_scope),
        Table("lcm_pending_memory", 1, transfer.session_scope),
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
