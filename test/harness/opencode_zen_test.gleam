//// OpenCode Zen's client identity, and the request that wears it.
////
//// The one other party that could catch a regression here is Zen's own
//// gateway, and it answers a badly shaped request with a refusal rather than
//// a test failure. So the shape it insists on — a session id of nine hex,
//// `ffe`, and fourteen base62, a user agent naming an OpenCode release, and
//// an agent request whose tool list carries OpenCode's own tool names — is
//// pinned here instead.
//// The resolve/stream regression also sends another model on the same upstream,
//// which a UI model switch that resolves a fresh upstream would miss.

import albedo/harness/extensions/opencode_zen/client
import albedo/harness/extensions/opencode_zen/wire
import albedo/openai_api/types
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should

const hex_digits = "0123456789abcdef"

fn all_in(text: String, allowed: String) -> Bool {
  text
  |> string.to_graphemes
  |> list.all(fn(char) { string.contains(allowed, char) })
}

fn tool_names(request: types.Request) -> List(String) {
  request.tools |> list.map(fn(tool) { tool.name })
}

fn request(tools: List(types.Tool)) -> types.Request {
  types.Request("glm-5.3-flash-free", None, [], tools, None, types.defaults)
}

fn named_tool(name: String) -> types.Tool {
  // The gateway reads the name and nothing else, so any schema will do.
  types.Tool(name, "does something", json.object([]), False)
}

pub fn zen_session_id_is_stable_per_session_and_distinct_between_them_test() -> Nil {
  // Zen routes a conversation and finds its cached prefix by this id, so a
  // resumed session has to keep it and two sessions must never share it.
  client.session("session-1") |> should.equal(client.session("session-1"))
  client.session("session-1") |> should.not_equal(client.session("session-2"))
}

pub fn zen_session_and_project_ids_keep_their_bytes_test() -> Nil {
  // Zen keys its cached prefix by the session id, so a changed derivation
  // would cost every resumed session its cache. seed-244's SHA-1 and
  // seed-188's tail digest begin with a zero byte.
  client.session("") |> should.equal("ses_da39a3ee5ffez0Z2tUrLDgfRu7")
  client.session("session-1") |> should.equal("ses_96c71081cffe7bGJM3H8STcPP0")
  client.session("héllo wörld ✓ 🚀")
  |> should.equal("ses_c83508386ffe7A5pmp610xsi2t")
  client.session("seed-244") |> should.equal("ses_00bc9f79affexJJXG6HTxMVQ7X")
  client.session("seed-188") |> should.equal("ses_5c28b41dfffe0DL6jI76CGK5te")
  client.project("") |> should.equal("da39a3ee5e6b4b0d3255bfef95601890afd80709")
  client.project("héllo wörld ✓ 🚀")
  |> should.equal("c835083866b7f0f1ab18ad805568e5753862c2b0")
  client.project("seed-244")
  |> should.equal("00bc9f79aeb6346203a80a37d9bbcb3c9d593b86")
}

pub fn zen_wears_opencode_s_client_identity_test() -> Nil {
  // The gateway reads the user agent to tell an official client from anything
  // else, and refuses the free tier without one that names an OpenCode release.
  client.user_agent() |> should.equal("opencode/latest/2.0.27/cli")
  let project = client.project("/home/fixture")
  project |> string.length |> should.equal(40)
  all_in(project, hex_digits) |> should.be_true
  client.project("/home/fixture") |> should.equal(project)
}

pub fn zen_free_tier_is_decided_by_the_model_id_test() -> Nil {
  client.free("glm-5.3-flash-free") |> should.be_true
  client.free("cat-jam-free") |> should.be_true
  client.free("deepseek-v4-pro") |> should.be_false
  client.free("glm-5.3-flash") |> should.be_false
  client.free("free") |> should.be_false
  client.free("model-Free") |> should.be_false
}

pub fn zen_free_lane_is_worn_for_a_free_model_or_a_credential_less_profile_test() -> Nil {
  // A `-free` model is the free lane whatever the profile holds.
  wire.free_lane("glm-5.3-flash-free", "sk-profile") |> should.be_true
  // `big-pickle` is served free without saying so in the id, and a profile
  // with no credential can only reach the free lane, so both take it.
  wire.free_lane("big-pickle", "") |> should.be_true
  wire.free_lane("big-pickle", "sk-profile") |> should.be_false
  wire.free_lane("claude-opus-5", "") |> should.be_true
  // A paid model on a keyed profile is albedo's own shape, not OpenCode's.
  wire.free_lane("claude-opus-5", "sk-profile") |> should.be_false
}

pub fn zen_free_lane_request_carries_opencode_s_tool_names_test() -> Nil {
  // The free lane answers an agent request only when its tool list carries the
  // names OpenCode's own agent sends. albedo's names are not among them, so
  // the quartet is appended after them.
  let shaped = wire.shape_for_free_lane(request([named_tool("python")]))
  let names = tool_names(shaped)
  ["bash", "glob", "grep", "read"]
  |> list.each(fn(name) { names |> list.contains(name) |> should.be_true })
  names |> list.first |> should.equal(Ok("python"))
}

pub fn zen_free_lane_request_adds_only_the_missing_fingerprint_tools_test() -> Nil {
  let shaped =
    wire.shape_for_free_lane(request([named_tool("bash"), named_tool("read")]))
  // The pair it already carried stays first; the rest of the quartet follows.
  tool_names(shaped) |> should.equal(["bash", "read", "glob", "grep"])
}

pub fn zen_free_lane_request_without_tools_becomes_an_agent_request_test() -> Nil {
  // A tool-free request is the utility lane, which wants OpenCode's own prompt
  // instead. albedo never sends one on a free model, and the reserved stubs
  // move it to the lane that takes any prompt.
  let shaped = wire.shape_for_free_lane(request([]))
  tool_names(shaped) |> should.equal(["bash", "glob", "grep", "read"])
}

pub fn zen_reused_upstream_selects_the_lane_for_each_sent_model_test() -> Nil {
  reused_upstream_lanes() |> should.be_true
}

@external(erlang, "albedo_opencode_zen_test_support", "reused_upstream_lanes")
fn reused_upstream_lanes() -> Bool
