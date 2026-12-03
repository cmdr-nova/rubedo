//// Bounded, read-only access to source-backed LCM nodes and transcript rows.

import albedo_lcm/graph
import albedo_sdk/compaction
import albedo_sdk/history as conversation
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/search
import albedo_sdk/storage
import albedo_sdk/tool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The kernel's `lcm` binding: lcm.list, lcm.grep, lcm.describe and
/// lcm.expand over this session's stored folds.
pub fn routes() -> List(host.Route) {
  [
    #("lcm", fn(context: host.Context, method, args) {
      respond(context.storage, context.session, method, args)
      |> result.map_error(fn(message) { #("lcm", message) })
    }),
  ]
}

fn respond(
  caller: storage.Storage,
  session: String,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, String) {
  case method {
    "lcm.list" -> {
      use #(limit, offset) <- result.try(rpc.args(
        args,
        ["limit", "offset"],
        {
          use limit <- decode.optional_field("limit", 20, decode.int)
          use offset <- decode.optional_field("offset", 0, decode.int)
          decode.success(#(limit, offset))
        },
        "lcm.list takes integer limit and offset",
      ))
      list_folds(caller, session, limit, offset)
    }
    "lcm.grep" -> {
      use #(pattern, limit, offset, summary_id) <- result.try(rpc.args(
        args,
        ["pattern", "limit", "offset", "summary_id"],
        {
          use pattern <- decode.field("pattern", decode.string)
          use limit <- decode.optional_field("limit", 10, decode.int)
          use offset <- decode.optional_field("offset", 0, decode.int)
          use summary_id <- decode.optional_field(
            "summary_id",
            None,
            decode.optional(decode.int),
          )
          decode.success(#(pattern, limit, offset, summary_id))
        },
        "lcm.grep takes a pattern string, integer limit and offset, and an integer or None summary_id",
      ))
      grep_page(caller, session, pattern, limit, offset, summary_id)
    }
    "lcm.describe" -> {
      use id <- result.try(rpc.args(
        args,
        ["id"],
        decode.field("id", decode.int, decode.success),
        "lcm.describe takes an integer node id",
      ))
      describe(caller, session, id)
    }
    "lcm.expand" -> {
      use #(id, offset, limit) <- result.try(rpc.args(
        args,
        ["id", "offset", "limit"],
        {
          use id <- decode.field("id", decode.int)
          use offset <- decode.optional_field("offset", 0, decode.int)
          use limit <- decode.optional_field("limit", 4000, decode.int)
          decode.success(#(id, offset, limit))
        },
        "lcm.expand takes an integer node id, offset and limit",
      ))
      expand(caller, session, id, offset, limit)
    }
    _ -> Error("unknown lcm operation")
  }
}

fn list_folds(
  caller: storage.Storage,
  session: String,
  limit: Int,
  offset: Int,
) -> Result(json.Json, String) {
  use _ <- result.try(compaction.require(
    offset >= 0,
    "LCM list offset must be nonnegative",
  ))
  let limit = int.clamp(limit, 1, 20)
  use page <- result.try(graph.list_page(caller, session, limit, offset))
  use spans <- result.try(graph.spans(
    caller,
    session,
    list.map(page.nodes, fn(item) { item.0 }),
  ))
  let next = offset + limit
  json.object([
    #("total", json.int(page.total)),
    #("offset", json.int(offset)),
    #("next_offset", tool.next_offset(next, next < page.total)),
    #(
      "folds",
      json.array(page.nodes, fn(item) {
        let #(node, frontier) = item
        json.object([
          #("id", json.int(node.id)),
          #("depth", json.int(node.depth)),
          #("first_seq", json.int(node.first_seq)),
          #("last_seq", json.int(node.last_seq)),
          #("frontier", json.bool(frontier)),
          #("cut_off", json.bool(node.cut_off)),
          #("when", case dict.get(spans, node.id) {
            Ok(#(first, last)) ->
              json.string(graph.stamp(first) <> " to " <> graph.stamp(last))
            Error(_) -> json.null()
          }),
          #("preview", json.string(tool.excerpt(node.summary, 200))),
        ])
      }),
    ),
  ])
  |> Ok
}

fn grep_page(
  caller: storage.Storage,
  session: String,
  pattern: String,
  limit: Int,
  offset: Int,
  summary_id: Option(Int),
) -> Result(json.Json, String) {
  use needle <- result.try(search.needle(pattern))
  use _ <- result.try(compaction.require(
    offset >= 0,
    "LCM search offset must be nonnegative",
  ))
  use scope <- result.try(case summary_id {
    Some(id) -> required_node(caller, session, id) |> result.map(Some)
    None -> Ok(None)
  })
  let limit = int.clamp(limit, 1, 20)
  let #(first, last) = case scope {
    None -> #(0, 9_223_372_036_854_775_807)
    Some(node) -> #(node.first_seq, node.last_seq)
  }
  use skip <- result.try(search.running_call(caller, session))
  use sources <- result.try(search.page_without(
    caller,
    session,
    needle,
    first,
    last,
    offset,
    limit,
    skip,
  ))
  use summaries <- result.try(graph.search_page(
    caller,
    session,
    scope,
    needle,
    limit,
    offset,
  ))
  use covering <- result.try(graph.covering_nodes(
    caller,
    session,
    list.map(sources.matches, fn(match) { match.seq }),
  ))
  let next = offset + limit
  json.object([
    #("pattern", json.string(string.trim(pattern))),
    #("offset", json.int(offset)),
    #("source_count", json.int(sources.count)),
    #("node_count", json.int(summaries.count)),
    #(
      "next_offset",
      tool.next_offset(next, next < sources.count || next < summaries.count),
    ),
    #(
      "sources",
      json.array(sources.matches, fn(match) {
        json.object([
          #("seq", json.int(match.seq)),
          #("kind", json.string(search.kind(match.text))),
          #("node_id", case dict.get(covering, match.seq) {
            Ok(id) -> json.int(id)
            Error(_) -> json.null()
          }),
          #("preview", json.string(search.preview(match.text, needle))),
        ])
      }),
    ),
    #(
      "nodes",
      json.array(summaries.nodes, fn(node) {
        json.object([
          #("id", json.int(node.id)),
          #("preview", json.string(search.preview(node.summary, needle))),
        ])
      }),
    ),
  ])
  |> Ok
}

fn describe(
  caller: storage.Storage,
  session: String,
  id: Int,
) -> Result(json.Json, String) {
  use node <- result.try(required_node(caller, session, id))
  use child_nodes <- result.try(graph.child_nodes(caller, node.id))
  json.object([
    #("id", json.int(node.id)),
    #("depth", json.int(node.depth)),
    #("first_seq", json.int(node.first_seq)),
    #("last_seq", json.int(node.last_seq)),
    #("cut_off", json.bool(node.cut_off)),
    #("children", json.array(child_nodes, fn(child) { json.int(child.id) })),
    #(
      "child_segments",
      json.array(child_nodes, fn(child) {
        json.object([
          #("id", json.int(child.id)),
          #("depth", json.int(child.depth)),
          #("first_seq", json.int(child.first_seq)),
          #("last_seq", json.int(child.last_seq)),
          #("cut_off", json.bool(child.cut_off)),
          #("summary", json.string(child.summary)),
        ])
      }),
    ),
    #("summary", json.string(node.summary)),
  ])
  |> Ok
}

fn expand(
  caller: storage.Storage,
  session: String,
  id: Int,
  offset: Int,
  limit: Int,
) -> Result(json.Json, String) {
  use _ <- result.try(compaction.require(
    offset >= 0,
    "LCM expansion offset must be nonnegative",
  ))
  use node <- result.try(required_node(caller, session, id))
  use snapshot <- result.try(conversation.snapshot(caller, session))
  use #(page, next, more) <- result.try(tool.source_page(
    caller,
    snapshot,
    node.first_seq,
    node.last_seq,
    "source",
    offset,
    limit,
  ))
  json.object([
    #("id", json.int(id)),
    #("offset", json.int(offset)),
    #("content", json.string(page)),
    #("next_offset", tool.next_offset(next, more)),
    #(
      "image_payloads",
      json.string("retained in transcript; text page shows metadata only"),
    ),
  ])
  |> Ok
}

fn required_node(
  caller: storage.Storage,
  session: String,
  id: Int,
) -> Result(graph.Node, String) {
  use found <- result.try(graph.node(caller, session, id))
  option.to_result(
    found,
    "LCM node "
      <> int.to_string(id)
      <> " not found in this session; node ids come from lcm.list or lcm.grep"
      <> " nodes, and transcript row seqs belong to transcript.read",
  )
}
