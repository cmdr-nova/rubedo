//// Durable LCM fold retrieval remains available across strategy changes.

import albedo/harness/compaction
import albedo/harness/extensions/lcm/core as lcm
import albedo/harness/extensions/lcm/graph
import albedo/harness/extensions/lcm/tools
import albedo/harness/extensions/lcm/transfer
import albedo/harness/sdk/extension

pub fn extension() -> extension.Extension {
  extension.Extension(
    "lcm-memory",
    "Read stored LCM folds and their transcript sources",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.ToolPlugin(
        "Stored LCM folds can remain after a compaction strategy changes; summaries may omit details, so check their sources. await lcm.list(limit=20, offset=0) pages every fold in this session with when its rows were written. await lcm.grep(pattern, limit=10, offset=0, summary_id=None) finds a case-insensitive literal term in the transcript and the summaries, naming each source match's covering node; the cell that runs it is not counted. await lcm.describe(id) returns one node, its source range and children. await lcm.expand(id, offset=0, limit=4000) reads the rows a node covers as text, each starting with a `[source #N · timestamp]` header; offset and limit count characters (limit at most 8000) and next_offset continues the page. Node ids come from lcm.list or lcm.grep; a transcript row seq is not a node id.",
        [],
        ["lcm"],
        tools.routes(),
      ),
      // Other strategies see stored folds through their compaction context;
      // the strategies that write the graph read it themselves.
      extension.ScopedFoldPlugin(compaction.ScopedFolds(
        "lcm",
        lcm.writers,
        lcm.stored_prior,
      )),
      // The graph belongs to every strategy that writes it, so it follows
      // history here, once, whichever strategy is installed.
      extension.FollowPlugin(graph.follow),
    ],
    extension.storage_initialise(graph.initialise),
    tables: graph.tables,
    reads: graph.reads,
    uses: [],
  )
}
