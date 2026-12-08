import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import albedo_sqlite/template
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_lcm/graph/sql/child_nodes.sql
///   src/albedo_lcm/graph/sql/read_node.sql
///   src/albedo_lcm/graph/sql/search_nodes.sql
///   src/albedo_lcm/graph/sql/search_scoped_nodes.sql
pub type NodeRow {
  NodeRow(
    id: Int,
    depth: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Int,
    written_by: Option(Int),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_lcm/graph/sql/list_row_starts.sql
pub type StartRow {
  StartRow(session: String, first_seq: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo_lcm/graph/sql/fork_nodes.sql
///   src/albedo_lcm/graph/sql/frontier.sql
pub type VoicedNodeRow {
  VoicedNodeRow(
    id: Int,
    depth: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Int,
    written_by: Option(Int),
    voice: String,
  )
}

fn node_row_decoder() -> decode.Decoder(NodeRow) {
  use id <- decode.field(0, decode.int)
  use depth <- decode.field(1, decode.int)
  use first_seq <- decode.field(2, decode.int)
  use last_seq <- decode.field(3, decode.int)
  use summary <- decode.field(4, decode.string)
  use cut_off <- decode.field(5, decode.int)
  use written_by <- decode.field(6, decode.optional(decode.int))
  decode.success(NodeRow(
    id:,
    depth:,
    first_seq:,
    last_seq:,
    summary:,
    cut_off:,
    written_by:,
  ))
}

fn start_row_decoder() -> decode.Decoder(StartRow) {
  use session <- decode.field(0, decode.string)
  use first_seq <- decode.field(1, decode.int)
  decode.success(StartRow(session:, first_seq:))
}

fn voiced_node_row_decoder() -> decode.Decoder(VoicedNodeRow) {
  use id <- decode.field(0, decode.int)
  use depth <- decode.field(1, decode.int)
  use first_seq <- decode.field(2, decode.int)
  use last_seq <- decode.field(3, decode.int)
  use summary <- decode.field(4, decode.string)
  use cut_off <- decode.field(5, decode.int)
  use written_by <- decode.field(6, decode.optional(decode.int))
  use voice <- decode.field(7, decode.string)
  decode.success(VoicedNodeRow(
    id:,
    depth:,
    first_seq:,
    last_seq:,
    summary:,
    cut_off:,
    written_by:,
    voice:,
  ))
}

/// Generated from src/albedo_lcm/graph/sql/backfill_node_cutoffs.sql
pub fn backfill_node_cutoffs(
  db db: sqlight.Connection,
  mark mark: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE lcm_compaction_node SET cut_off=1 WHERE summary LIKE '%' || @mark",
    on: db,
    with: [sqlight.text(mark)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/backfill_pending_cutoffs.sql
pub fn backfill_pending_cutoffs(
  db db: sqlight.Connection,
  mark mark: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE lcm_pending_memory SET cut_off=1 WHERE summary LIKE '%' || @mark",
    on: db,
    with: [sqlight.text(mark)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/child_nodes.sql
pub fn child_nodes(
  db db: sqlight.Connection,
  parent parent: Int,
) -> Result(List(NodeRow), String) {
  albedo_sqlite.rows(
    "SELECT n.id, n.depth, n.first_seq, n.last_seq, n.summary, n.cut_off, n.written_by FROM lcm_compaction_node n JOIN lcm_compaction_edge e ON e.child = n.id WHERE e.parent = @parent ORDER BY e.position",
    on: db,
    with: [sqlight.int(parent)],
    expecting: node_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/count_nodes.sql
pub fn count_nodes(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS count FROM lcm_compaction_node WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/covering_node.sql
pub fn covering_node(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT n.id FROM lcm_compaction_node n WHERE n.session = @session AND n.first_seq <= @seq AND n.last_seq >= @seq AND NOT EXISTS ( SELECT 1 FROM lcm_compaction_edge e WHERE e.child = n.id ) ORDER BY n.first_seq, n.id LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.int(seq)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/covering_nodes.sql
pub type CoveringNodesRow {
  CoveringNodesRow(seq: Int, node: Option(Int))
}

/// Generated from src/albedo_lcm/graph/sql/covering_nodes.sql
pub fn covering_nodes(
  db db: sqlight.Connection,
  seqs seqs: String,
  session session: String,
) -> Result(List(CoveringNodesRow), String) {
  albedo_sqlite.rows(
    "WITH requested AS ( SELECT CAST(value AS INTEGER) AS seq FROM json_each(@seqs) ), frontier AS MATERIALIZED ( SELECT n.id, n.first_seq, n.last_seq FROM lcm_compaction_node n WHERE n.session = @session AND n.first_seq <= (SELECT max(seq) FROM requested) AND n.last_seq >= (SELECT min(seq) FROM requested) AND NOT EXISTS ( SELECT 1 FROM lcm_compaction_edge e WHERE e.child = n.id ) ) SELECT seq, ( SELECT id FROM frontier WHERE first_seq <= requested.seq AND last_seq >= requested.seq ORDER BY first_seq, id LIMIT 1 ) AS node FROM requested",
    on: db,
    with: [sqlight.text(seqs), sqlight.text(session)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use node <- decode.field(1, decode.optional(decode.int))
      decode.success(CoveringNodesRow(seq:, node:))
    },
  )
}

/// Generated from src/albedo_lcm/graph/sql/delete_empty_state.sql
pub fn delete_empty_state(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_compaction_state WHERE session = @session AND NOT EXISTS ( SELECT 1 FROM lcm_compaction_node WHERE session = @session AND depth = 0 )",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/delete_pending.sql
pub fn delete_pending(
  db db: sqlight.Connection,
  session session: String,
  id id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_pending_memory WHERE session = @session AND id = @id",
    on: db,
    with: [sqlight.text(session), sqlight.int(id)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/delete_session_edges.sql
pub fn delete_session_edges(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_compaction_edge WHERE child IN ( SELECT id FROM lcm_compaction_node WHERE session = @session ) OR parent IN ( SELECT id FROM lcm_compaction_node WHERE session = @session )",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/delete_session_nodes.sql
pub fn delete_session_nodes(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_compaction_node WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/delete_session_pending.sql
pub fn delete_session_pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_pending_memory WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/delete_session_state.sql
pub fn delete_session_state(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_compaction_state WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/fork_edges.sql
pub type ForkEdgesRow {
  ForkEdgesRow(child: Int, parent: Int, position: Int)
}

/// Generated from src/albedo_lcm/graph/sql/fork_edges.sql
pub fn fork_edges(
  db db: sqlight.Connection,
  session session: String,
  checkpoint checkpoint: Int,
) -> Result(List(ForkEdgesRow), String) {
  albedo_sqlite.rows(
    "SELECT e.child, e.parent, e.position FROM lcm_compaction_edge e JOIN lcm_compaction_node p ON p.id = e.parent WHERE p.session = @session AND p.last_seq <= @checkpoint ORDER BY e.parent, e.position",
    on: db,
    with: [sqlight.text(session), sqlight.int(checkpoint)],
    expecting: {
      use child <- decode.field(0, decode.int)
      use parent <- decode.field(1, decode.int)
      use position <- decode.field(2, decode.int)
      decode.success(ForkEdgesRow(child:, parent:, position:))
    },
  )
}

/// Generated from src/albedo_lcm/graph/sql/fork_nodes.sql
pub fn fork_nodes(
  db db: sqlight.Connection,
  session session: String,
  checkpoint checkpoint: Int,
) -> Result(List(VoicedNodeRow), String) {
  albedo_sqlite.rows(
    "SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by, voice FROM lcm_compaction_node WHERE session = @session AND last_seq <= @checkpoint ORDER BY id",
    on: db,
    with: [sqlight.text(session), sqlight.int(checkpoint)],
    expecting: voiced_node_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/fork_pending.sql
pub type ForkPendingRow {
  ForkPendingRow(
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Int,
    written_by: Option(Int),
  )
}

/// Generated from src/albedo_lcm/graph/sql/fork_pending.sql
pub fn fork_pending(
  db db: sqlight.Connection,
  session session: String,
  checkpoint checkpoint: Int,
) -> Result(List(ForkPendingRow), String) {
  albedo_sqlite.rows(
    "SELECT first_seq, last_seq, summary, cut_off, written_by FROM lcm_pending_memory WHERE session = @session AND last_seq <= @checkpoint ORDER BY first_seq, id",
    on: db,
    with: [sqlight.text(session), sqlight.int(checkpoint)],
    expecting: {
      use first_seq <- decode.field(0, decode.int)
      use last_seq <- decode.field(1, decode.int)
      use summary <- decode.field(2, decode.string)
      use cut_off <- decode.field(3, decode.int)
      use written_by <- decode.field(4, decode.optional(decode.int))
      decode.success(ForkPendingRow(
        first_seq:,
        last_seq:,
        summary:,
        cut_off:,
        written_by:,
      ))
    },
  )
}

/// Generated from src/albedo_lcm/graph/sql/frontier.sql
pub fn frontier(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(VoicedNodeRow), String) {
  albedo_sqlite.rows(
    "SELECT n.id, n.depth, n.first_seq, n.last_seq, n.summary, n.cut_off, n.written_by, n.voice FROM lcm_compaction_node n LEFT JOIN lcm_compaction_edge e ON e.child = n.id WHERE n.session = @session AND e.child IS NULL ORDER BY n.first_seq, n.id",
    on: db,
    with: [sqlight.text(session)],
    expecting: voiced_node_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_lcm/graph/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS lcm_compaction_state(session TEXT PRIMARY KEY REFERENCES sessions(id),last_seq INTEGER NOT NULL CHECK(last_seq >= 0)); CREATE TABLE IF NOT EXISTS lcm_compaction_node(id INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),depth INTEGER NOT NULL CHECK(depth >= 0),first_seq INTEGER NOT NULL,last_seq INTEGER NOT NULL,summary TEXT NOT NULL); CREATE INDEX IF NOT EXISTS lcm_compaction_node_session ON lcm_compaction_node(session,first_seq); CREATE TABLE IF NOT EXISTS lcm_compaction_edge(child INTEGER PRIMARY KEY REFERENCES lcm_compaction_node(id),parent INTEGER NOT NULL REFERENCES lcm_compaction_node(id),position INTEGER NOT NULL CHECK(position >= 0)); CREATE INDEX IF NOT EXISTS lcm_compaction_edge_parent ON lcm_compaction_edge(parent,position); CREATE TABLE IF NOT EXISTS lcm_pending_memory(id INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),first_seq INTEGER NOT NULL,last_seq INTEGER NOT NULL CHECK(last_seq >= first_seq),summary TEXT NOT NULL); CREATE INDEX IF NOT EXISTS lcm_pending_memory_session ON lcm_pending_memory(session,first_seq);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_lcm/graph/sql/insert_edge.sql
pub fn insert_edge(
  db db: sqlight.Connection,
  child child: Int,
  parent parent: Int,
  position position: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO lcm_compaction_edge(child, parent, position) VALUES (@child, @parent, @position)",
    on: db,
    with: [sqlight.int(child), sqlight.int(parent), sqlight.int(position)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/insert_node.sql
pub fn insert_node(
  db db: sqlight.Connection,
  session session: String,
  depth depth: Int,
  first_seq first_seq: Int,
  last_seq last_seq: Int,
  summary summary: String,
  cut_off cut_off: Int,
  written_by written_by: Option(Int),
  voice voice: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO lcm_compaction_node( session, depth, first_seq, last_seq, summary, cut_off, written_by, voice ) VALUES ( @session, @depth, @first_seq, @last_seq, @summary, @cut_off, @written_by, @voice ) RETURNING id",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(depth),
      sqlight.int(first_seq),
      sqlight.int(last_seq),
      sqlight.text(summary),
      sqlight.int(cut_off),
      sqlight.nullable(sqlight.int, written_by),
      sqlight.text(voice),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/insert_pending.sql
pub fn insert_pending(
  db db: sqlight.Connection,
  session session: String,
  first_seq first_seq: Int,
  last_seq last_seq: Int,
  summary summary: String,
  cut_off cut_off: Int,
  written_by written_by: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO lcm_pending_memory( session, first_seq, last_seq, summary, cut_off, written_by ) VALUES ( @session, @first_seq, @last_seq, @summary, @cut_off, @written_by )",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(first_seq),
      sqlight.int(last_seq),
      sqlight.text(summary),
      sqlight.int(cut_off),
      sqlight.nullable(sqlight.int, written_by),
    ],
  )
}

/// Generated from src/albedo_lcm/graph/sql/insert_state.sql
pub fn insert_state(
  db db: sqlight.Connection,
  session session: Option(String),
  last_seq last_seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO lcm_compaction_state(session, last_seq) VALUES (@session, @last_seq)",
    on: db,
    with: [sqlight.nullable(sqlight.text, session), sqlight.int(last_seq)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/installed_count.sql
pub fn installed_count(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS count FROM sqlite_schema WHERE type = 'table' AND name = 'lcm_compaction_node'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/list_nodes.sql
pub type ListNodesRow {
  ListNodesRow(
    id: Int,
    depth: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Int,
    written_by: Option(Int),
    frontier: Int,
  )
}

/// Generated from src/albedo_lcm/graph/sql/list_nodes.sql
pub fn list_nodes(
  db db: sqlight.Connection,
  session session: String,
  page_limit page_limit: Int,
  page_offset page_offset: Int,
) -> Result(List(ListNodesRow), String) {
  albedo_sqlite.rows(
    "SELECT n.id, n.depth, n.first_seq, n.last_seq, n.summary, n.cut_off, n.written_by, CAST(NOT EXISTS ( SELECT 1 FROM lcm_compaction_edge e WHERE e.child = n.id ) AS INTEGER) AS frontier FROM lcm_compaction_node n WHERE n.session = @session ORDER BY n.id LIMIT @page_limit OFFSET @page_offset",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(page_limit),
      sqlight.int(page_offset),
    ],
    expecting: {
      use id <- decode.field(0, decode.int)
      use depth <- decode.field(1, decode.int)
      use first_seq <- decode.field(2, decode.int)
      use last_seq <- decode.field(3, decode.int)
      use summary <- decode.field(4, decode.string)
      use cut_off <- decode.field(5, decode.int)
      use written_by <- decode.field(6, decode.optional(decode.int))
      use frontier <- decode.field(7, decode.int)
      decode.success(ListNodesRow(
        id:,
        depth:,
        first_seq:,
        last_seq:,
        summary:,
        cut_off:,
        written_by:,
        frontier:,
      ))
    },
  )
}

/// Generated from src/albedo_lcm/graph/sql/list_pending.sql
pub type ListPendingRow {
  ListPendingRow(
    id: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Int,
    written_by: Option(Int),
  )
}

/// Generated from src/albedo_lcm/graph/sql/list_pending.sql
pub fn list_pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ListPendingRow), String) {
  albedo_sqlite.rows(
    "SELECT id, first_seq, last_seq, summary, cut_off, written_by FROM lcm_pending_memory WHERE session = @session ORDER BY first_seq, id",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.int)
      use first_seq <- decode.field(1, decode.int)
      use last_seq <- decode.field(2, decode.int)
      use summary <- decode.field(3, decode.string)
      use cut_off <- decode.field(4, decode.int)
      use written_by <- decode.field(5, decode.optional(decode.int))
      decode.success(ListPendingRow(
        id:,
        first_seq:,
        last_seq:,
        summary:,
        cut_off:,
        written_by:,
      ))
    },
  )
}

/// Generated from src/albedo_lcm/graph/sql/list_row_starts.sql
pub fn list_row_starts(
  db db: sqlight.Connection,
) -> Result(List(StartRow), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session, first_seq FROM lcm_compaction_node UNION SELECT DISTINCT session, first_seq FROM lcm_pending_memory ORDER BY session, first_seq",
    on: db,
    with: [],
    expecting: start_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/parent_session.sql
pub fn parent_session(
  db db: sqlight.Connection,
  parent parent: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT session FROM lcm_compaction_node WHERE id = @parent",
    on: db,
    with: [sqlight.int(parent)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/read_last_seq.sql
pub fn read_last_seq(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT last_seq FROM lcm_compaction_state WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/read_node.sql
pub fn read_node(
  db db: sqlight.Connection,
  session session: String,
  id id: Int,
) -> Result(List(NodeRow), String) {
  albedo_sqlite.rows(
    "SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by FROM lcm_compaction_node WHERE session = @session AND id = @id",
    on: db,
    with: [sqlight.text(session), sqlight.int(id)],
    expecting: node_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/reform_node.sql
pub fn reform_node(
  db db: sqlight.Connection,
  summary summary: String,
  cut_off cut_off: Int,
  written_by written_by: Option(Int),
  voice voice: String,
  session session: String,
  id id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE lcm_compaction_node SET summary = @summary, cut_off = @cut_off, written_by = @written_by, voice = @voice WHERE session = @session AND id = @id",
    on: db,
    with: [
      sqlight.text(summary),
      sqlight.int(cut_off),
      sqlight.nullable(sqlight.int, written_by),
      sqlight.text(voice),
      sqlight.text(session),
      sqlight.int(id),
    ],
  )
}

/// Generated from src/albedo_lcm/graph/sql/repair_node_first_seq.sql
pub fn repair_node_first_seq(
  db db: sqlight.Connection,
  next_seq next_seq: Int,
  session session: String,
  old_seq old_seq: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE lcm_compaction_node SET first_seq = @next_seq WHERE session = @session AND first_seq = @old_seq AND last_seq >= @next_seq RETURNING id",
    on: db,
    with: [sqlight.int(next_seq), sqlight.text(session), sqlight.int(old_seq)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/repair_pending_first_seq.sql
pub fn repair_pending_first_seq(
  db db: sqlight.Connection,
  next_seq next_seq: Int,
  session session: String,
  old_seq old_seq: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE lcm_pending_memory SET first_seq = @next_seq WHERE session = @session AND first_seq = @old_seq AND last_seq >= @next_seq RETURNING id",
    on: db,
    with: [sqlight.int(next_seq), sqlight.text(session), sqlight.int(old_seq)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/rewind_state.sql
pub fn rewind_state(
  db db: sqlight.Connection,
  session session: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE lcm_compaction_state SET last_seq = ( SELECT MAX(last_seq) FROM lcm_compaction_node WHERE session = @session AND depth = 0 ) WHERE session = @session",
    on: db,
    with: [sqlight.nullable(sqlight.text, session)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/search_nodes.sql
pub fn search_nodes(
  db db: sqlight.Connection,
  session session: String,
  after_id after_id: Int,
  upper_id upper_id: Int,
) -> Result(List(NodeRow), String) {
  albedo_sqlite.rows(
    "SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by FROM lcm_compaction_node WHERE session = @session AND id > @after_id AND id <= @upper_id ORDER BY id LIMIT 128",
    on: db,
    with: [sqlight.text(session), sqlight.int(after_id), sqlight.int(upper_id)],
    expecting: node_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/search_scoped_nodes.sql
pub fn search_scoped_nodes(
  db db: sqlight.Connection,
  session session: String,
  first_seq first_seq: Int,
  last_seq last_seq: Int,
  after_id after_id: Int,
  upper_id upper_id: Int,
) -> Result(List(NodeRow), String) {
  albedo_sqlite.rows(
    "SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by FROM lcm_compaction_node INDEXED BY lcm_compaction_node_session WHERE session = @session AND first_seq >= @first_seq AND last_seq <= @last_seq AND id > @after_id AND id <= @upper_id ORDER BY id LIMIT 128",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(first_seq),
      sqlight.int(last_seq),
      sqlight.int(after_id),
      sqlight.int(upper_id),
    ],
    expecting: node_row_decoder(),
  )
}

/// Generated from src/albedo_lcm/graph/sql/search_span_predicate.sql
pub const search_span_predicate = "AND first_seq >= ? AND last_seq <= ?"

/// Generated from src/albedo_lcm/graph/sql/search_upper.sql
pub fn search_upper(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT COALESCE(MAX(id), 0) AS upper_id FROM lcm_compaction_node WHERE 1",
      " AND session = @session",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.text(session)]),
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_lcm/graph/sql/truncate_edges.sql
pub fn truncate_edges(
  db db: sqlight.Connection,
  session session: String,
  keep_through keep_through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_compaction_edge WHERE child IN ( SELECT id FROM lcm_compaction_node WHERE session = @session AND last_seq > @keep_through ) OR parent IN ( SELECT id FROM lcm_compaction_node WHERE session = @session AND last_seq > @keep_through )",
    on: db,
    with: [sqlight.text(session), sqlight.int(keep_through)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/truncate_nodes.sql
pub fn truncate_nodes(
  db db: sqlight.Connection,
  session session: String,
  keep_through keep_through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_compaction_node WHERE session = @session AND last_seq > @keep_through",
    on: db,
    with: [sqlight.text(session), sqlight.int(keep_through)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/truncate_pending.sql
pub fn truncate_pending(
  db db: sqlight.Connection,
  session session: String,
  keep_through keep_through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM lcm_pending_memory WHERE session = @session AND last_seq > @keep_through",
    on: db,
    with: [sqlight.text(session), sqlight.int(keep_through)],
  )
}

/// Generated from src/albedo_lcm/graph/sql/upgrade_nodes.sql
pub fn upgrade_nodes(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_lcm/graph/sql/upgrade_nodes.sql",
      #("lcm_compaction_node", [
        #(
          "voice",
          "ALTER TABLE lcm_compaction_node ADD COLUMN voice TEXT NOT NULL DEFAULT 'spec';",
        ),
        #(
          "cut_off",
          "ALTER TABLE lcm_compaction_node ADD COLUMN cut_off INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "written_by",
          "ALTER TABLE lcm_compaction_node ADD COLUMN written_by INTEGER;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_lcm/graph/sql/upgrade_pending.sql
pub fn upgrade_pending(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_lcm/graph/sql/upgrade_pending.sql",
      #("lcm_pending_memory", [
        #(
          "cut_off",
          "ALTER TABLE lcm_pending_memory ADD COLUMN cut_off INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "written_by",
          "ALTER TABLE lcm_pending_memory ADD COLUMN written_by INTEGER;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_lcm/graph/sql/upsert_state.sql
pub fn upsert_state(
  db db: sqlight.Connection,
  session session: Option(String),
  last_seq last_seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO lcm_compaction_state(session, last_seq) VALUES (@session, @last_seq) ON CONFLICT (session) DO UPDATE SET last_seq = excluded.last_seq",
    on: db,
    with: [sqlight.nullable(sqlight.text, session), sqlight.int(last_seq)],
  )
}
