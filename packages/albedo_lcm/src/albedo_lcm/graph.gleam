//// Derived summary tree. The transcript remains the authority for every leaf.

import albedo_clock
import albedo_sdk/compaction
import albedo_sdk/follow
import albedo_sdk/history
import albedo_sdk/storage
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// `cut_off` is true when the summarizer's output limit stopped the reply
/// that wrote `summary` (`compaction.Summary`). `written_by` is the provider
/// request that wrote it, or `None` for a node written before requests were
/// linked or without a call of its own.
pub type Node {
  Node(
    id: Int,
    depth: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Bool,
    written_by: Option(Int),
  )
}

pub type Leaf {
  Leaf(
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Bool,
    written_by: Option(Int),
  )
}

/// A memory `persistent-agent` formed ahead of need: written, but not shown
/// yet. Publishing it makes it a depth-0 node and moves the cursor past it.
pub type Pending {
  Pending(
    id: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Bool,
    written_by: Option(Int),
  )
}

/// How a node's text is written: as a spec for coding work (`coding-lcm`),
/// or as the agent's own first-person memory (`persistent-agent`).
pub const spec_voice = "spec"

pub const memory_voice = "memory"

/// The tables LCM creates. `coding-lcm` and `lcm-memory` declare them, and
/// `persistent-agent` reaches them through this module.
pub const tables = [
  "lcm_compaction_state", "lcm_compaction_node", "lcm_compaction_edge",
  "lcm_pending_memory",
]

/// The owner of the LCM tables. This module's public functions run their
/// SQL under the owner's handle, which `storage.as_owner` gives a caller
/// that declares `extension.FeaturePlugin(graph.owner())`.
pub fn owner() -> storage.Owner {
  storage.owned_by("lcm-memory", tables)
}

/// The owner's handle for a caller's, reading or writing the graph of
/// `session`: refused for another session than the caller's handle is
/// bound to unless its extension declares `History` (`storage.as_owner`).
/// `None` is for work on no session's graph.
fn owned(
  caller: storage.Storage,
  session: Option(String),
) -> Result(storage.Storage, String) {
  storage.as_owner(caller, owner(), session)
}

/// The owner's handle for reading the edges below node `parent`, checked
/// against the session whose graph holds it. A node no graph holds has no
/// edges, and is checked against no session.
fn owned_below(
  caller: storage.Storage,
  parent: Int,
) -> Result(storage.Storage, String) {
  use ledger <- result.try(owned(caller, None))
  use sessions <- result.try(storage.read(
    ledger,
    "SELECT session FROM lcm_compaction_node WHERE id=?",
    [sqlight.int(parent)],
    decode.field(0, decode.string, decode.success),
  ))
  case sessions {
    [session, ..] -> owned(caller, Some(session))
    [] -> Ok(ledger)
  }
}

pub fn initialise(caller: storage.Storage) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, None))
  storage.query(ledger, fn(db) {
    use _ <- result.try(storage.exec(
      db,
      "CREATE TABLE IF NOT EXISTS lcm_compaction_state(session TEXT PRIMARY KEY REFERENCES sessions(id),last_seq INTEGER NOT NULL CHECK(last_seq >= 0)); CREATE TABLE IF NOT EXISTS lcm_compaction_node(id INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),depth INTEGER NOT NULL CHECK(depth >= 0),first_seq INTEGER NOT NULL,last_seq INTEGER NOT NULL,summary TEXT NOT NULL); CREATE INDEX IF NOT EXISTS lcm_compaction_node_session ON lcm_compaction_node(session,first_seq); CREATE TABLE IF NOT EXISTS lcm_compaction_edge(child INTEGER PRIMARY KEY REFERENCES lcm_compaction_node(id),parent INTEGER NOT NULL REFERENCES lcm_compaction_node(id),position INTEGER NOT NULL CHECK(position >= 0)); CREATE INDEX IF NOT EXISTS lcm_compaction_edge_parent ON lcm_compaction_edge(parent,position); CREATE TABLE IF NOT EXISTS lcm_pending_memory(id INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),first_seq INTEGER NOT NULL,last_seq INTEGER NOT NULL CHECK(last_seq >= first_seq),summary TEXT NOT NULL); CREATE INDEX IF NOT EXISTS lcm_pending_memory_session ON lcm_pending_memory(session,first_seq);",
    ))
    // Nodes written before `persistent-agent` shared the graph are specs.
    use _ <- result.try(add_column(
      db,
      "lcm_compaction_node",
      "voice",
      "TEXT NOT NULL DEFAULT 'spec'",
    ))
    use _ <- result.try(add_cut_off(db, "lcm_compaction_node"))
    use _ <- result.try(add_cut_off(db, "lcm_pending_memory"))
    // Nodes written before it stay unlinked.
    use _ <- result.try(add_column(
      db,
      "lcm_compaction_node",
      "written_by",
      "INTEGER",
    ))
    add_column(db, "lcm_pending_memory", "written_by", "INTEGER")
    |> result.replace(Nil)
  })
}

/// Adds `cut_off` to `table` and marks the summaries written before it that
/// end with `compaction.cut_off_mark`. This is the only reader of the mark,
/// and it runs once, in the transaction that adds the column.
fn add_cut_off(db: sqlight.Connection, table: String) -> Result(Nil, String) {
  storage.transaction(db, fn() {
    use added <- result.try(add_column(
      db,
      table,
      "cut_off",
      "INTEGER NOT NULL DEFAULT 0",
    ))
    use <- bool.guard(!added, Ok(Nil))
    storage.run(
      db,
      "UPDATE " <> table <> " SET cut_off=1 WHERE summary LIKE '%' || ?",
      [sqlight.text(compaction.cut_off_mark)],
    )
  })
}

/// Adds `column` to `table` unless it is there. Answers whether it added it.
fn add_column(
  db: sqlight.Connection,
  table: String,
  column: String,
  definition: String,
) -> Result(Bool, String) {
  use columns <- result.try(storage.rows(
    db,
    "SELECT name FROM pragma_table_info(?)",
    [sqlight.text(table)],
    decode.field(0, decode.string, decode.success),
  ))
  use <- bool.guard(list.contains(columns, column), Ok(False))
  storage.exec(
    db,
    "ALTER TABLE " <> table <> " ADD COLUMN " <> column <> " " <> definition,
  )
  |> result.replace(True)
}

/// Deletes a session's summary graph, edges first: they reference its nodes.
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(
    storage.run(
      db,
      "DELETE FROM lcm_compaction_edge WHERE child IN (SELECT id FROM lcm_compaction_node WHERE session=?1) OR parent IN (SELECT id FROM lcm_compaction_node WHERE session=?1)",
      [sqlight.text(session)],
    ),
  )
  storage.forget_session(
    db,
    ["lcm_compaction_state", "lcm_compaction_node", "lcm_pending_memory"],
    session,
  )
}

/// The single row `sql` answers, or `None` when it answers none.
fn one_row(
  ledger: storage.Storage,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(Option(a), String) {
  storage.read(ledger, sql, arguments, decoder)
  |> result.map(fn(rows) {
    case rows {
      [value] -> Some(value)
      _ -> None
    }
  })
}

pub fn storage_available(caller: storage.Storage) -> Result(Bool, String) {
  use ledger <- result.try(owned(caller, None))
  one_row(
    ledger,
    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='lcm_compaction_node'",
    [],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(count) { count == Some(1) })
}

pub fn last_seq(
  caller: storage.Storage,
  session: String,
) -> Result(Int, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  one_row(
    ledger,
    "SELECT last_seq FROM lcm_compaction_state WHERE session=?",
    [sqlight.text(session)],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(value) { option.unwrap(value, 0) })
}

pub fn frontier(
  caller: storage.Storage,
  session: String,
) -> Result(List(Node), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.read(
    ledger,
    "SELECT n.id,n.depth,n.first_seq,n.last_seq,n.summary,n.cut_off,n.written_by FROM lcm_compaction_node n LEFT JOIN lcm_compaction_edge e ON e.child=n.id WHERE n.session=? AND e.child IS NULL ORDER BY n.first_seq,n.id",
    [sqlight.text(session)],
    node_decoder(),
  )
}

pub fn node(
  caller: storage.Storage,
  session: String,
  id: Int,
) -> Result(Option(Node), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  one_row(
    ledger,
    "SELECT id,depth,first_seq,last_seq,summary,cut_off,written_by FROM lcm_compaction_node WHERE session=? AND id=?",
    [sqlight.text(session), sqlight.int(id)],
    node_decoder(),
  )
}

pub fn children(
  caller: storage.Storage,
  parent: Int,
) -> Result(List(Int), String) {
  use ledger <- result.try(owned_below(caller, parent))
  storage.read(
    ledger,
    "SELECT child FROM lcm_compaction_edge WHERE parent=? ORDER BY position",
    [sqlight.int(parent)],
    decode.field(0, decode.int, decode.success),
  )
}

pub fn child_nodes(
  caller: storage.Storage,
  parent: Int,
) -> Result(List(Node), String) {
  use ledger <- result.try(owned_below(caller, parent))
  storage.read(
    ledger,
    "SELECT n.id,n.depth,n.first_seq,n.last_seq,n.summary,n.cut_off,n.written_by FROM lcm_compaction_node n JOIN lcm_compaction_edge e ON e.child=n.id WHERE e.parent=? ORDER BY e.position",
    [sqlight.int(parent)],
    node_decoder(),
  )
}

/// Keep the graph in step with a forked or truncated transcript.
pub fn follow(
  db: sqlight.Connection,
  change: follow.Change,
) -> Result(Nil, String) {
  case change {
    follow.Forked(source, branch, checkpoint, source_seqs, branch_seqs) ->
      inherit_fork_prefix(
        db,
        source,
        branch,
        checkpoint,
        source_seqs,
        branch_seqs,
      )
    follow.Truncated(session, keep_through) ->
      truncate(db, session, keep_through)
    follow.WorktreeRemoved(..) | follow.WorktreeCreated -> Ok(Nil)
  }
}

/// Copy only summary nodes and pending memories whose complete source span
/// survives a transcript fork. The fork transaction owns this connection, so either transcript and
/// remapped graph both commit or neither does. A node crossing the checkpoint
/// is omitted; its complete children can still become the branch frontier.
fn inherit_fork_prefix(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  source_seqs: List(Int),
  branch_seqs: List(Int),
) -> Result(Nil, String) {
  use installed <- result.try(storage.rows(
    db,
    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='lcm_compaction_node'",
    [],
    decode.field(0, decode.int, decode.success),
  ))
  use nodes <- result.try(case installed {
    [0] -> Ok([])
    [1] ->
      storage.rows(
        db,
        "SELECT id,depth,first_seq,last_seq,summary,cut_off,written_by FROM lcm_compaction_node WHERE session=? AND last_seq<=? ORDER BY id",
        [sqlight.text(source), sqlight.int(checkpoint)],
        node_decoder(),
      )
    _ -> Error("could not inspect installed LCM storage")
  })
  use voices <- result.try(case nodes {
    [] -> Ok([])
    _ ->
      storage.rows(
        db,
        "SELECT id,voice FROM lcm_compaction_node WHERE session=? AND last_seq<=?",
        [sqlight.text(source), sqlight.int(checkpoint)],
        {
          use id <- decode.field(0, decode.int)
          use voice <- decode.field(1, decode.string)
          decode.success(#(id, voice))
        },
      )
  })
  use _ <- result.try(case nodes {
    [] -> Ok(Nil)
    _ ->
      inherit_nodes(
        db,
        source,
        branch,
        checkpoint,
        source_seqs,
        branch_seqs,
        nodes,
        dict.from_list(voices),
      )
  })
  case installed {
    [1] ->
      inherit_pending(db, source, branch, checkpoint, source_seqs, branch_seqs)
    _ -> Ok(Nil)
  }
}

/// Copy the pending memories whose whole span survives the fork, as a
/// rewind keeps them, with their rows remapped to the branch's.
fn inherit_pending(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  source_seqs: List(Int),
  branch_seqs: List(Int),
) -> Result(Nil, String) {
  use pending <- result.try(
    storage.rows(
      db,
      "SELECT first_seq,last_seq,summary,cut_off,written_by FROM lcm_pending_memory WHERE session=? AND last_seq<=? ORDER BY first_seq,id",
      [sqlight.text(source), sqlight.int(checkpoint)],
      {
        use first <- decode.field(0, decode.int)
        use last <- decode.field(1, decode.int)
        use summary <- decode.field(2, decode.string)
        use cut_off <- decode.field(3, sqlight.decode_bool())
        use written_by <- decode.field(4, decode.optional(decode.int))
        decode.success(#(first, last, summary, cut_off, written_by))
      },
    ),
  )
  use <- bool.guard(pending == [], Ok(Nil))
  use seq_map <- result.try(
    list.strict_zip(source_seqs, branch_seqs)
    |> result.map(dict.from_list)
    |> result.replace_error("fork transcript copy changed its source row count"),
  )
  list.try_each(pending, fn(memory) {
    let #(first, last, summary, cut_off, written_by) = memory
    use first <- result.try(mapped(seq_map, first))
    use last <- result.try(mapped(seq_map, last))
    storage.run(
      db,
      "INSERT INTO lcm_pending_memory(session,first_seq,last_seq,summary,cut_off,written_by) VALUES(?,?,?,?,?,?)",
      [
        sqlight.text(branch),
        sqlight.int(first),
        sqlight.int(last),
        sqlight.text(summary),
        sqlight.bool(cut_off),
        sqlight.nullable(sqlight.int, written_by),
      ],
    )
  })
}

fn inherit_nodes(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  source_seqs: List(Int),
  branch_seqs: List(Int),
  nodes: List(Node),
  voices: Dict(Int, String),
) -> Result(Nil, String) {
  use seq_map <- result.try(
    list.strict_zip(source_seqs, branch_seqs)
    |> result.map(dict.from_list)
    |> result.replace_error("fork transcript copy changed its source row count"),
  )
  use node_map <- result.try(
    list.try_fold(nodes, dict.new(), fn(node_map, node) {
      use first <- result.try(mapped(seq_map, node.first_seq))
      use last <- result.try(mapped(seq_map, node.last_seq))
      use id <- result.try(insert_node(
        db,
        branch,
        node.depth,
        first,
        last,
        node.summary,
        node.cut_off,
        node.written_by,
        dict.get(voices, node.id) |> result.unwrap(spec_voice),
      ))
      Ok(dict.insert(node_map, node.id, id))
    }),
  )
  use edges <- result.try(
    storage.rows(
      db,
      "SELECT e.child,e.parent,e.position FROM lcm_compaction_edge e JOIN lcm_compaction_node p ON p.id=e.parent WHERE p.session=? AND p.last_seq<=? ORDER BY e.parent,e.position",
      [sqlight.text(source), sqlight.int(checkpoint)],
      {
        use child <- decode.field(0, decode.int)
        use parent <- decode.field(1, decode.int)
        use position <- decode.field(2, decode.int)
        decode.success(#(child, parent, position))
      },
    ),
  )
  use _ <- result.try(
    list.try_each(edges, fn(edge) {
      use child <- result.try(mapped(node_map, edge.0))
      use parent <- result.try(mapped(node_map, edge.1))
      storage.run(
        db,
        "INSERT INTO lcm_compaction_edge(child,parent,position) VALUES(?,?,?)",
        [sqlight.int(child), sqlight.int(parent), sqlight.int(edge.2)],
      )
    }),
  )
  let covered =
    list.fold(nodes, 0, fn(highest, node) {
      case node.depth == 0 {
        True -> int.max(highest, node.last_seq)
        False -> highest
      }
    })
  case covered {
    0 -> Ok(Nil)
    covered -> {
      use remapped <- result.try(mapped(seq_map, covered))
      storage.run(
        db,
        "INSERT INTO lcm_compaction_state(session,last_seq) VALUES(?,?)",
        [sqlight.text(branch), sqlight.int(remapped)],
      )
    }
  }
}

fn mapped(mapping: Dict(Int, Int), original: Int) -> Result(Int, String) {
  dict.get(mapping, original)
  |> result.replace_error("fork has no matching source row")
}

/// Drop the summary nodes whose source span reaches past `keep_through`, with
/// their edges, once the transcript rows after it are gone. Complete children
/// of a dropped parent stay and become the frontier again, as in a fork, and
/// the cursor falls back to the last row a surviving leaf covers.
fn truncate(
  db: sqlight.Connection,
  session: String,
  keep_through: Int,
) -> Result(Nil, String) {
  use installed <- result.try(storage.rows(
    db,
    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='lcm_compaction_node'",
    [],
    decode.field(0, decode.int, decode.success),
  ))
  case installed {
    [0] -> Ok(Nil)
    [1] -> {
      let arguments = [sqlight.text(session), sqlight.int(keep_through)]
      use _ <- result.try(storage.run(
        db,
        "DELETE FROM lcm_compaction_edge WHERE child IN (SELECT id FROM lcm_compaction_node WHERE session=?1 AND last_seq>?2) OR parent IN (SELECT id FROM lcm_compaction_node WHERE session=?1 AND last_seq>?2)",
        arguments,
      ))
      use _ <- result.try(storage.run(
        db,
        "DELETE FROM lcm_compaction_node WHERE session=? AND last_seq>?",
        arguments,
      ))
      use _ <- result.try(storage.run(
        db,
        "DELETE FROM lcm_pending_memory WHERE session=? AND last_seq>?",
        arguments,
      ))
      use _ <- result.try(
        storage.run(
          db,
          "DELETE FROM lcm_compaction_state WHERE session=?1 AND NOT EXISTS(SELECT 1 FROM lcm_compaction_node WHERE session=?1 AND depth=0)",
          [sqlight.text(session)],
        ),
      )
      storage.run(
        db,
        "UPDATE lcm_compaction_state SET last_seq=(SELECT MAX(last_seq) FROM lcm_compaction_node WHERE session=?1 AND depth=0) WHERE session=?1",
        [sqlight.text(session)],
      )
    }
    _ -> Error("could not inspect installed LCM storage")
  }
}

/// A failed summary never advances the cursor. Persist a complete successful
/// batch and its last covered source in one transaction.
pub fn save_leaves(
  caller: storage.Storage,
  session: String,
  leaves: List(Leaf),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  save_leaves_as(ledger, session, leaves, spec_voice)
}

/// `save_leaves`, written in `voice`.
pub fn save_leaves_as(
  caller: storage.Storage,
  session: String,
  leaves: List(Leaf),
  voice: String,
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  case list.last(leaves) {
    Error(_) -> Ok(Nil)
    Ok(last) ->
      storage.query(ledger, fn(db) {
        storage.transaction(db, fn() {
          use _ <- result.try(
            list.try_each(leaves, fn(leaf) {
              insert_node(
                db,
                session,
                0,
                leaf.first_seq,
                leaf.last_seq,
                leaf.summary,
                leaf.cut_off,
                leaf.written_by,
                voice,
              )
              |> result.replace(Nil)
            }),
          )
          storage.run(
            db,
            "INSERT INTO lcm_compaction_state(session,last_seq) VALUES(?,?) ON CONFLICT(session) DO UPDATE SET last_seq=excluded.last_seq",
            [sqlight.text(session), sqlight.int(last.last_seq)],
          )
        })
      })
  }
}

/// Condensed nodes point to existing children; leaf ranges still lead directly
/// to the immutable transcript. Only one parent can claim each child.
pub fn save_parent(
  caller: storage.Storage,
  session: String,
  children: List(Node),
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
) -> Result(Int, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  save_parent_as(
    ledger,
    session,
    children,
    summary,
    cut_off,
    written_by,
    spec_voice,
  )
}

/// `save_parent`, written in `voice`.
pub fn save_parent_as(
  caller: storage.Storage,
  session: String,
  children: List(Node),
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
  voice: String,
) -> Result(Int, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  case children, list.last(children) {
    [first, ..], Ok(last) ->
      storage.query(ledger, fn(db) {
        storage.transaction(db, fn() {
          let depth =
            1
            + list.fold(children, 0, fn(highest, child) {
              int.max(highest, child.depth)
            })
          use parent <- result.try(insert_node(
            db,
            session,
            depth,
            first.first_seq,
            last.last_seq,
            summary,
            cut_off,
            written_by,
            voice,
          ))
          use _ <- result.try(
            children
            |> list.index_map(fn(child, position) { #(child.id, position) })
            |> list.try_each(fn(item) {
              storage.run(
                db,
                "INSERT INTO lcm_compaction_edge(child,parent,position) VALUES(?,?,?)",
                [
                  sqlight.int(item.0),
                  sqlight.int(parent),
                  sqlight.int(item.1),
                ],
              )
            }),
          )
          Ok(parent)
        })
      })
    _, _ -> Error("LCM needs at least one node to condense")
  }
}

fn node_decoder() -> decode.Decoder(Node) {
  use id <- decode.field(0, decode.int)
  use depth <- decode.field(1, decode.int)
  use first <- decode.field(2, decode.int)
  use last <- decode.field(3, decode.int)
  use summary <- decode.field(4, decode.string)
  use cut_off <- decode.field(5, sqlight.decode_bool())
  use written_by <- decode.field(6, decode.optional(decode.int))
  decode.success(Node(id, depth, first, last, summary, cut_off, written_by))
}

fn insert_node(
  db: sqlight.Connection,
  session: String,
  depth: Int,
  first: Int,
  last: Int,
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
  voice: String,
) -> Result(Int, String) {
  use rows <- result.try(storage.rows(
    db,
    "INSERT INTO lcm_compaction_node(session,depth,first_seq,last_seq,summary,cut_off,written_by,voice) VALUES(?,?,?,?,?,?,?,?) RETURNING id",
    [
      sqlight.text(session),
      sqlight.int(depth),
      sqlight.int(first),
      sqlight.int(last),
      sqlight.text(summary),
      sqlight.bool(cut_off),
      sqlight.nullable(sqlight.int, written_by),
      sqlight.text(voice),
    ],
    decode.field(0, decode.int, decode.success),
  ))
  case rows {
    [id] -> Ok(id)
    _ -> Error("LCM node insert returned no identity")
  }
}

pub type NodeListPage {
  NodeListPage(total: Int, nodes: List(#(Node, Bool)))
}

/// Count and fetch one node page in the same store turn. Frontier membership
/// is determined for returned nodes without loading every summary.
pub fn list_page(
  caller: storage.Storage,
  session: String,
  limit: Int,
  offset: Int,
) -> Result(NodeListPage, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.snapshot(ledger, fn(db) {
    use total <- result.try(storage.one(
      db,
      "SELECT COUNT(*) FROM lcm_compaction_node WHERE session=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
      "could not count LCM nodes",
    ))
    use nodes <- result.try(
      storage.rows(
        db,
        "SELECT n.id,n.depth,n.first_seq,n.last_seq,n.summary,n.cut_off,n.written_by,NOT EXISTS(SELECT 1 FROM lcm_compaction_edge e WHERE e.child=n.id) FROM lcm_compaction_node n WHERE n.session=? ORDER BY n.id LIMIT ? OFFSET ?",
        [sqlight.text(session), sqlight.int(limit), sqlight.int(offset)],
        {
          use node <- decode.then(node_decoder())
          use frontier <- decode.field(7, decode.int)
          decode.success(#(node, frontier == 1))
        },
      ),
    )
    Ok(NodeListPage(total, nodes))
  })
}

pub type NodeSearchPage {
  NodeSearchPage(count: Int, nodes: List(Node))
}

/// Unicode matching remains in Gleam; SQLite lower only folds ASCII. Count
/// every match in the scoped range while retaining only the requested page.
pub fn search_page(
  caller: storage.Storage,
  session: String,
  scope: Option(Node),
  needle: String,
  limit: Int,
  offset: Int,
) -> Result(NodeSearchPage, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  let #(where, arguments) = case scope {
    None -> #("session=?", [sqlight.text(session)])
    Some(node) -> #("session=? AND first_seq>=? AND last_seq<=?", [
      sqlight.text(session),
      sqlight.int(node.first_seq),
      sqlight.int(node.last_seq),
    ])
  }
  use upper <- result.try(one_row(
    ledger,
    "SELECT COALESCE(MAX(id),0) FROM lcm_compaction_node WHERE " <> where,
    arguments,
    decode.field(0, decode.int, decode.success),
  ))
  search_node_pages(
    ledger,
    where,
    arguments,
    option.unwrap(upper, 0),
    0,
    needle,
    limit,
    offset,
    NodeSearchPage(0, []),
  )
  |> result.map(fn(page) {
    NodeSearchPage(page.count, list.reverse(page.nodes))
  })
}

fn search_node_pages(
  ledger: storage.Storage,
  where: String,
  arguments: List(sqlight.Value),
  upper: Int,
  after: Int,
  needle: String,
  limit: Int,
  offset: Int,
  page: NodeSearchPage,
) -> Result(NodeSearchPage, String) {
  use nodes <- result.try(storage.read(
    ledger,
    "SELECT id,depth,first_seq,last_seq,summary,cut_off,written_by FROM lcm_compaction_node WHERE "
      <> where
      <> " AND id>? AND id<=? ORDER BY id LIMIT 128",
    list.append(arguments, [sqlight.int(after), sqlight.int(upper)]),
    node_decoder(),
  ))
  let page =
    list.fold(nodes, page, fn(page, node) {
      case string.contains(string.lowercase(node.summary), needle) {
        False -> page
        True -> {
          let kept = case page.count >= offset && page.count - offset < limit {
            True -> [node, ..page.nodes]
            False -> page.nodes
          }
          NodeSearchPage(page.count + 1, kept)
        }
      }
    })
  case list.last(nodes) {
    Error(_) -> Ok(page)
    Ok(last) ->
      case list.length(nodes) < 128 {
        True -> Ok(page)
        False ->
          search_node_pages(
            ledger,
            where,
            arguments,
            upper,
            last.id,
            needle,
            limit,
            offset,
            page,
          )
      }
  }
}

/// The first frontier node covering each requested source, in frontier order.
/// Only IDs are read; retrieval pages do not need every frontier summary.
pub fn covering_nodes(
  caller: storage.Storage,
  session: String,
  seqs: List(Int),
) -> Result(Dict(Int, Int), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.snapshot(ledger, fn(db) {
    list.try_fold(seqs, dict.new(), fn(found, seq) {
      use rows <- result.try(storage.rows(
        db,
        "SELECT n.id FROM lcm_compaction_node n WHERE n.session=? AND n.first_seq<=? AND n.last_seq>=? AND NOT EXISTS(SELECT 1 FROM lcm_compaction_edge e WHERE e.child=n.id) ORDER BY n.first_seq,n.id LIMIT 1",
        [sqlight.text(session), sqlight.int(seq), sqlight.int(seq)],
        decode.field(0, decode.int, decode.success),
      ))
      Ok(case rows {
        [id] -> dict.insert(found, seq, id)
        _ -> found
      })
    })
  })
}

/// The memories formed ahead of need and not yet published, oldest first.
pub fn pending(
  caller: storage.Storage,
  session: String,
) -> Result(List(Pending), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.read(
    ledger,
    "SELECT id,first_seq,last_seq,summary,cut_off,written_by FROM lcm_pending_memory WHERE session=? ORDER BY first_seq,id",
    [sqlight.text(session)],
    {
      use id <- decode.field(0, decode.int)
      use first <- decode.field(1, decode.int)
      use last <- decode.field(2, decode.int)
      use summary <- decode.field(3, decode.string)
      use cut_off <- decode.field(4, sqlight.decode_bool())
      use written_by <- decode.field(5, decode.optional(decode.int))
      decode.success(Pending(id, first, last, summary, cut_off, written_by))
    },
  )
}

/// Keeps a memory formed ahead of need. It changes nothing a request shows.
pub fn save_pending(
  caller: storage.Storage,
  session: String,
  first_seq: Int,
  last_seq: Int,
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.write(
    ledger,
    "INSERT INTO lcm_pending_memory(session,first_seq,last_seq,summary,cut_off,written_by) VALUES(?,?,?,?,?,?)",
    [
      sqlight.text(session),
      sqlight.int(first_seq),
      sqlight.int(last_seq),
      sqlight.text(summary),
      sqlight.bool(cut_off),
      sqlight.nullable(sqlight.int, written_by),
    ],
  )
}

/// Pending memories become depth-0 memory nodes in one transaction, and the
/// cursor moves past the last; `stale` pending memories are dropped with
/// them, so none ever overlaps what is published.
pub fn publish(
  caller: storage.Storage,
  session: String,
  ready: List(Pending),
  stale: List(Pending),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  case list.last(ready) {
    Error(_) -> drop_pending(ledger, session, stale)
    Ok(last) ->
      storage.query(ledger, fn(db) {
        storage.transaction(db, fn() {
          use _ <- result.try(
            list.try_each(ready, fn(memory) {
              insert_node(
                db,
                session,
                0,
                memory.first_seq,
                memory.last_seq,
                memory.summary,
                memory.cut_off,
                memory.written_by,
                memory_voice,
              )
              |> result.replace(Nil)
            }),
          )
          use _ <- result.try(delete_pending(
            db,
            session,
            list.append(ready, stale),
          ))
          storage.run(
            db,
            "INSERT INTO lcm_compaction_state(session,last_seq) VALUES(?,?) ON CONFLICT(session) DO UPDATE SET last_seq=excluded.last_seq",
            [sqlight.text(session), sqlight.int(last.last_seq)],
          )
        })
      })
  }
}

/// Drops pending memories that no longer fit what is published.
pub fn drop_pending(
  caller: storage.Storage,
  session: String,
  memories: List(Pending),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  case memories {
    [] -> Ok(Nil)
    _ -> storage.query(ledger, fn(db) { delete_pending(db, session, memories) })
  }
}

fn delete_pending(
  db: sqlight.Connection,
  session: String,
  memories: List(Pending),
) -> Result(Nil, String) {
  list.try_each(memories, fn(memory) {
    storage.run(db, "DELETE FROM lcm_pending_memory WHERE session=? AND id=?", [
      sqlight.text(session),
      sqlight.int(memory.id),
    ])
  })
}

/// Rewrites one node's text in the agent's own voice, keeping its place,
/// its source range and its children.
pub fn reform(
  caller: storage.Storage,
  session: String,
  id: Int,
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.write(
    ledger,
    "UPDATE lcm_compaction_node SET summary=?,cut_off=?,written_by=?,voice=? WHERE session=? AND id=?",
    [
      sqlight.text(summary),
      sqlight.bool(cut_off),
      sqlight.nullable(sqlight.int, written_by),
      sqlight.text(memory_voice),
      sqlight.text(session),
      sqlight.int(id),
    ],
  )
}

/// Each frontier node's voice.
pub fn frontier_voices(
  caller: storage.Storage,
  session: String,
) -> Result(Dict(Int, String), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.read(
    ledger,
    "SELECT n.id,n.voice FROM lcm_compaction_node n LEFT JOIN lcm_compaction_edge e ON e.child=n.id WHERE n.session=? AND e.child IS NULL",
    [sqlight.text(session)],
    {
      use id <- decode.field(0, decode.int)
      use voice <- decode.field(1, decode.string)
      decode.success(#(id, voice))
    },
  )
  |> result.map(dict.from_list)
}

/// When the first and the last source row of each node were written, in
/// milliseconds; a node whose rows are gone is left out.
pub fn spans(
  caller: storage.Storage,
  session: String,
  nodes: List(Node),
) -> Result(Dict(Int, #(Int, Int)), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  use found <- result.map(history.spans(
    ledger,
    session,
    list.map(nodes, fn(node) { #(node.first_seq, node.last_seq) }),
  ))
  list.zip(nodes, found)
  |> list.fold(dict.new(), fn(spans, pair) {
    case pair {
      #(node, Some(span)) -> dict.insert(spans, node.id, span)
      #(_, None) -> spans
    }
  })
}

/// A moment in the daemon machine's local time with its offset and weekday
/// ("Sun Nov 1 2026, 8:53am UTC-5"). It never says "today", so a memory's
/// header reads the same on every later request.
pub fn stamp(ms: Int) -> String {
  let albedo_clock.LocalParts(
    #(year, month_number, day),
    #(hour, minute, _),
    weekday,
    offset,
  ) = albedo_clock.local_parts(ms)
  let weekday = case weekday {
    1 -> "Mon"
    2 -> "Tue"
    3 -> "Wed"
    4 -> "Thu"
    5 -> "Fri"
    6 -> "Sat"
    _ -> "Sun"
  }
  weekday
  <> " "
  <> month(month_number)
  <> " "
  <> int.to_string(day)
  <> " "
  <> int.to_string(year)
  <> ", "
  <> time_text(hour, minute, offset)
}

fn two(value: Int) -> String {
  string.pad_start(int.to_string(value), 2, "0")
}

fn month(value: Int) -> String {
  case value {
    1 -> "Jan"
    2 -> "Feb"
    3 -> "Mar"
    4 -> "Apr"
    5 -> "May"
    6 -> "Jun"
    7 -> "Jul"
    8 -> "Aug"
    9 -> "Sep"
    10 -> "Oct"
    11 -> "Nov"
    _ -> "Dec"
  }
}

fn time_text(hour: Int, minute: Int, offset: Int) -> String {
  let half = case hour < 12 {
    True -> "am"
    False -> "pm"
  }
  let hour = case hour % 12 {
    0 -> 12
    hour_12 -> hour_12
  }
  int.to_string(hour) <> ":" <> two(minute) <> half <> " " <> zone(offset)
}

fn zone(minutes: Int) -> String {
  case minutes {
    0 -> "UTC"
    _ -> {
      let sign = case minutes < 0 {
        True -> "-"
        False -> "+"
      }
      let minutes = int.absolute_value(minutes)
      "UTC"
      <> sign
      <> int.to_string(minutes / 60)
      <> case minutes % 60 {
        0 -> ""
        rest -> ":" <> two(rest)
      }
    }
  }
}
