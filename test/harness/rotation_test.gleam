//// Account quota, capacity routing, and exact pool ordering require provider
//// limit states and captured clocks the E2E fake provider cannot reproduce.

import albedo/harness/extensions/antigravity/accounts as antigravity_accounts
import albedo/harness/extensions/antigravity/extension as antigravity
import albedo/harness/extensions/claude/accounts as claude_accounts
import albedo/harness/extensions/claude/extension as claude
import albedo/harness/extensions/codex/extension as codex
import albedo/harness/extensions/codex/wire as codex_wire
import albedo/harness/extensions/openai/extension as openai
import albedo/harness/extensions/opencode_go/extension as opencode_go
import albedo/harness/extensions/opencode_go/wire as opencode_go_wire
import albedo_clock
import albedo_gemini/stream as gemini_stream
import albedo_model as types
import albedo_model/refusal
import albedo_openai
import albedo_openai/opencode as gateway
import albedo_sdk/accounts
import albedo_sdk/auth_accounts
import albedo_sdk/credential_store
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/usage_feed
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should

const google_accounts =
  "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"access\":\"a1\",\"refresh\":\"r1\",\"expires\":9999999999999,\"projectId\":\"p1\",\"email\":\"one@example.com\"},{\"type\":\"oauth\",\"access\":\"a2\",\"refresh\":\"r2\",\"expires\":9999999999999,\"projectId\":\"p2\",\"email\":\"two@example.com\"}]}}"

/// The same two accounts, with the public ids a pinned profile names.
const pinned_accounts =
  "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"_albedo_account_id\":\"public-one\",\"access\":\"a1\",\"refresh\":\"r1\",\"expires\":9999999999999,\"projectId\":\"p1\",\"email\":\"one@example.com\"},{\"type\":\"oauth\",\"_albedo_account_id\":\"public-two\",\"access\":\"a2\",\"refresh\":\"r2\",\"expires\":9999999999999,\"projectId\":\"p2\",\"email\":\"two@example.com\"}]}}"

const pinned_config =
  "{\"providers\":{\"pinned\":{\"accountId\":\"public-one\"}}}"

const claude_quota =
  "{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"You have exhausted your capacity on this model.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"QUOTA_EXHAUSTED\",\"metadata\":{\"model\":\"claude-sonnet-5-5-high\",\"quotaResetDelay\":\"2h3m4.5s\"}},{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"7384.5s\"}]}}"

const gemini_quota =
  "{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"You have exhausted your capacity on this model.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"QUOTA_EXHAUSTED\",\"metadata\":{\"model\":\"gemini-3.8-flash-medium\",\"quotaResetDelay\":\"2h3m4.5s\"}},{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"7384.5s\"}]}}"

const quota =
  "{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"You have exhausted your capacity on this model.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"QUOTA_EXHAUSTED\",\"metadata\":{\"quotaResetDelay\":\"2h3m4.5s\"}},{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"7384.5s\"}]}}"

const capacity =
  "{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"No capacity available for model\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"MODEL_CAPACITY_EXHAUSTED\"}]}}"

fn request() -> types.Request {
  albedo_openai.request("gemini-3-flash", [types.User("hi")])
}

/// Answers 429 with `body` for the listed accounts and fails plainly for any
/// other, recording each account tried.
fn limited_stream(
  limited: List(String),
  refused: types.Error,
  tried: process.Subject(String),
  key: fn(account) -> String,
) -> fn(account, a, b) -> Result(c, types.Error) {
  fn(account, _request, _on_event) {
    process.send(tried, key(account))
    case list.contains(limited, key(account)) {
      True -> Error(refused)
      False -> Error(refusal.openai(500, "sibling answered"))
    }
  }
}

/// The limit a wire's refusal carries, as the rotation hands it to `mark`.
fn limit_of(refused: types.Error) -> types.RateLimit {
  let assert types.Refused(types.RateLimited(limit), ..) = refused
  limit
}

/// A rotation that ended on a 429 limit, whatever reset time it carried.
fn should_be_limited(outcome: Result(a, types.Error)) -> Nil {
  let assert Error(types.Refused(types.RateLimited(_), Some(429), _)) = outcome
  Nil
}

fn drain(tried: process.Subject(String), found: List(String)) -> List(String) {
  case process.receive(tried, 0) {
    Ok(token) -> drain(tried, [token, ..found])
    Error(_) -> list.reverse(found)
  }
}

fn no_wait(_: Int) -> Nil {
  panic as "a sibling had room; nothing should wait"
}

fn token(access: antigravity.Access) -> String {
  access.token
}

/// A request racing a cache's expiry, such as a warming ping, gives up at
/// its first limit: a sibling or a wait would land it after the cache is gone.
pub fn an_impatient_request_neither_hops_nor_waits_test() -> Nil {
  let tried = process.new_subject()
  let pool =
    rotation.Pool(
      current: fn() { Ok("a2") },
      mark: fn(_, _) { Some(rotation.Marked(types.Brief, True)) },
      same: fn(a, b) { a == b },
      stream: limited_stream(
        ["a1", "a2"],
        antigravity_accounts.refusal(429, capacity),
        tried,
        fn(account) { account },
      ),
      reject: fn(_) { Nil },
    )
  let upstream =
    rotation.upstream(
      "https://cloudcode.example",
      types.ChatCompletions,
      pool,
      "a1",
      fn(_, _) { None },
      fn(account) { account },
      types.any_images,
    )
  let ping =
    types.Request(
      ..request(),
      options: types.Options(..types.defaults, patient: False),
    )
  upstream.stream(ping, fn(_) { types.Continue })
  |> should_be_limited
  drain(tried, []) |> should.equal(["a2"])
}

pub fn antigravity_sessions_spread_and_stick_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", google_accounts)
  let pool = fn(session) {
    antigravity.pool(home, session, fn(_, _, _) {
      Error(types.Timeout(types.Connecting, 1))
    })
  }
  let assert Ok(first) = { pool("session-1") }.current()
  let assert Ok(again) = { pool("session-1") }.current()
  again |> should.equal(first)
  let assert Ok(other) = { pool("session-2") }.current()
  { other.access.token == first.access.token } |> should.be_false
  cleanup(root)
}

pub fn antigravity_quota_moves_the_request_to_a_sibling_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", google_accounts)
  let tried = process.new_subject()
  let pool =
    antigravity.pool(
      home,
      "quota-session",
      limited_stream(
        ["a1", "a2"],
        antigravity_accounts.refusal(429, quota),
        tried,
        token,
      ),
    )
  let assert Ok(first) = pool.current()
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(
      8,
      0,
      fn(_) { panic as "a spent quota lasts hours; it must not be waited on" },
      False,
    ),
    fn(_) { Nil },
  )
  |> should_be_limited
  list.length(drain(tried, [])) |> should.equal(2)

  // Both accounts show their limit in /login, and the failure says so.
  let assert [one, two] =
    auth_accounts.accounts(home, antigravity.login(google()))
  string.contains(one.detail, "limited until") |> should.be_true
  string.contains(two.detail, "limited until") |> should.be_true
  let assert Ok(last) = pool.current()
  let assert Some(message) =
    antigravity.explain(
      home,
      "",
      last,
      antigravity_accounts.refusal(429, quota),
    )
  string.contains(message, "quota exhausted") |> should.be_true
  string.contains(message, "no other Google account") |> should.be_true
  cleanup(root)
}

/// A profile pinned to one account cannot rotate to its sibling, so a 429 on
/// it must not invite the user to resend: the same account would answer again.
pub fn antigravity_pinned_profile_names_its_account_instead_of_a_sibling_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", pinned_accounts)
  let _ = write(home, "config.json", pinned_config)
  let assert Ok([snapshot, ..]) = antigravity_accounts.all(home)
  let one =
    antigravity.Connection(
      snapshot,
      antigravity.Access("a1", "p1", "one@example.com"),
    )
  let assert Some(message) =
    antigravity.explain(
      home,
      "pinned",
      one,
      antigravity_accounts.refusal(429, gemini_quota),
    )
  string.contains(message, "pinned to one@example.com") |> should.be_true
  string.contains(message, "two@example.com") |> should.be_false
  string.contains(message, "next turn will use") |> should.be_false
  string.contains(message, "Send your message again") |> should.be_false
  cleanup(root)

  // Unpinned, the same 429 does hand the next turn to the sibling.
  let #(free_root, _, free_home) = fixture()
  let _ = write(free_home, "creds.json", pinned_accounts)
  let assert Ok([snapshot, ..]) = antigravity_accounts.all(free_home)
  let one =
    antigravity.Connection(
      snapshot,
      antigravity.Access("a1", "p1", "one@example.com"),
    )
  let assert Some(open) =
    antigravity.explain(
      free_home,
      "",
      one,
      antigravity_accounts.refusal(429, gemini_quota),
    )
  string.contains(open, "pinned to") |> should.be_false
  string.contains(open, "next turn will use two@example.com") |> should.be_true
  cleanup(free_root)
}

/// Claude behind Cloud Code Assist is held to Anthropic's 2000px rule, so an
/// oversized image is fitted before the request rather than refused after it.
pub fn antigravity_claude_quota_leaves_gemini_served_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", google_accounts)
  let tried = process.new_subject()
  let claude_pool =
    antigravity.pool_for_model(
      home,
      "claude-session",
      "claude-sonnet-4-6",
      limited_stream(
        ["a1"],
        antigravity_accounts.refusal(429, claude_quota),
        tried,
        token,
      ),
    )
  let assert Ok(first) = claude_pool.current()
  first.access.token |> should.equal("a1")

  // Account a1 hits a Claude 429 and hops to sibling a2.
  rotation.stream(
    claude_pool,
    first,
    albedo_openai.request("claude-sonnet-4-6", [types.User("hi")]),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  let attempts = drain(tried, [])
  attempts |> should.equal(["a1", "a2"])

  // Claude requests now treat a1 as limited and stick to a2.
  let assert Ok(claude_next) = claude_pool.current()
  claude_next.access.token |> should.equal("a2")

  // But Gemini requests on the same session/account are NOT walled: a1 still serves Gemini!
  let gemini_pool =
    antigravity.pool_for_model(home, "gemini-1", "gemini-3-flash", fn(_, _, _) {
      Error(types.Timeout(types.Connecting, 1))
    })
  let assert Ok(gemini_served) = gemini_pool.current()
  gemini_served.access.token |> should.equal("a1")

  // /login shows a1 is limited specifically on Claude.
  let assert [one, two] =
    auth_accounts.accounts(home, antigravity.login(google()))
  string.contains(one.detail, "limited on Claude until") |> should.be_true
  string.contains(two.detail, "limited on Claude until") |> should.be_false

  // When all accounts exhaust their Claude quota, explain names the Claude meter.
  let both_tried = process.new_subject()
  let both_claude_pool =
    antigravity.pool_for_model(
      home,
      "both-claude-session",
      "claude-sonnet-4-6",
      limited_stream(
        ["a1", "a2"],
        antigravity_accounts.refusal(429, claude_quota),
        both_tried,
        token,
      ),
    )
  let assert Ok(c1) = both_claude_pool.current()
  rotation.stream(
    both_claude_pool,
    c1,
    albedo_openai.request("claude-sonnet-4-6", [types.User("hi")]),
    fn(_) { types.Continue },
    rotation.Budget(
      8,
      0,
      fn(_) { panic as "a spent quota lasts hours; it must not be waited on" },
      False,
    ),
    fn(_) { Nil },
  )
  |> should_be_limited
  let assert Ok(last) = both_claude_pool.current()
  let assert Some(claude_msg) =
    antigravity.explain(
      home,
      "",
      last,
      antigravity_accounts.refusal(429, claude_quota),
    )
  string.contains(claude_msg, "Antigravity Claude quota exhausted")
  |> should.be_true
  string.contains(claude_msg, "its claude meter") |> should.be_true
  string.contains(
    claude_msg,
    "no other Google account has room on the Claude meter",
  )
  |> should.be_true

  // Both a1 and a2 are now limited on Claude. When a2 also exhausts Gemini, and
  // then a1 exhausts Gemini, no accounts have room on Gemini, and refusal message names
  // the Gemini meter while mentioning sibling a2's Claude limit.
  let assert Some(_) =
    antigravity.explain(
      home,
      "",
      claude_next,
      antigravity_accounts.refusal(429, gemini_quota),
    )
  let assert Some(gemini_msg) =
    antigravity.explain(
      home,
      "",
      first,
      antigravity_accounts.refusal(429, gemini_quota),
    )
  string.contains(
    gemini_msg,
    "Antigravity Gemini quota exhausted for one@example.com",
  )
  |> should.be_true
  string.contains(gemini_msg, "its gemini meter") |> should.be_true
  string.contains(
    gemini_msg,
    "no other Google account has room on the Gemini meter.",
  )
  |> should.be_true
  string.contains(gemini_msg, "two@example.com is limited on Claude until")
  |> should.be_true

  cleanup(root)
}

pub fn antigravity_hands_off_when_one_account_is_spent_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", google_accounts)
  let tried = process.new_subject()
  let pool =
    antigravity.pool(
      home,
      "handoff-session",
      limited_stream(
        ["a1", "a2"],
        antigravity_accounts.refusal(429, quota),
        tried,
        token,
      ),
    )
  let assert Ok(first) = pool.current()
  let pool =
    rotation.Pool(
      ..pool,
      stream: limited_stream(
        [first.access.token],
        antigravity_accounts.refusal(429, quota),
        tried,
        fn(connection: antigravity.Connection) { connection.access.token },
      ),
    )
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  let attempts = drain(tried, [])
  attempts |> list.length |> should.equal(2)
  list.first(attempts) |> should.equal(Ok(first.access.token))
  // The session now sticks to the sibling until the quota resets.
  let assert Ok(next) = pool.current()
  { next.access.token == first.access.token } |> should.be_false
  cleanup(root)
}

pub fn antigravity_capacity_waits_without_moving_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", google_accounts)
  let tried = process.new_subject()
  let paused = process.new_subject()
  let pool =
    antigravity.pool(
      home,
      "capacity-session",
      limited_stream(
        ["a1", "a2"],
        antigravity_accounts.refusal(429, capacity),
        tried,
        token,
      ),
    )
  let assert Ok(first) = pool.current()
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(
      8,
      0,
      fn(delay) { process.send(paused, int.to_string(delay)) },
      False,
    ),
    fn(_) { Nil },
  )
  |> should_be_limited
  // Capacity is the model's, not the account's: the same account each time.
  drain(tried, []) |> list.unique |> should.equal([first.access.token])
  drain(paused, []) |> should.equal(["4000", "8000", "15000", "30000"])
  cleanup(root)
}

const codex_accounts =
  "{\"accounts\":{\"openai-codex\":[{\"type\":\"oauth\",\"_albedo_account_id\":\"one\",\"access\":\"codex-one\",\"refresh\":\"refresh-one\",\"accountId\":\"acct-one\",\"expires\":9999999999999,\"selected\":true},{\"type\":\"oauth\",\"_albedo_account_id\":\"two\",\"access\":\"codex-two\",\"refresh\":\"refresh-two\",\"accountId\":\"acct-two\",\"expires\":9999999999999},{\"type\":\"oauth\",\"_albedo_account_id\":\"three\",\"access\":\"codex-three\",\"refresh\":\"refresh-three\",\"accountId\":\"acct-three\",\"expires\":9999999999999}]}}"

const codex_profiles =
  "{\"providers\":{\"plain\":{\"extension\":\"codex\"},\"pinned\":{\"extension\":\"codex\",\"accountId\":\"one\"},\"last\":{\"extension\":\"codex\",\"accountIds\":[\"one\"]},\"rotating\":{\"extension\":\"codex\",\"accountIds\":[\"one\",\"two\"]}}}"

pub fn codex_plain_rejected_account_does_not_switch_on_this_or_later_turns_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", codex_accounts)
  let _ = write(home, "config.json", codex_profiles)
  let tried = process.new_subject()
  let pool =
    codex.profile_pool(home, "plain-session", "plain", fn(client, _, _) {
      process.send(tried, client.connection.api_key)
      Error(codex_wire.refusal(401, "revoked"))
    })
  let assert Ok(first) = pool.current()
  first.client.connection.api_key |> should.equal("codex-one")
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(codex_wire.refusal(401, "revoked")))
  drain(tried, []) |> should.equal(["codex-one"])
  let assert Some(message) =
    codex.profile_failure(
      home,
      "plain",
      first,
      codex_wire.refusal(401, "revoked"),
    )
  string.ends_with(message, "run /login") |> should.be_true
  let assert Ok(again) = pool.current()
  again.client.connection.api_key |> should.equal("codex-one")
  cleanup(root)
}

pub fn codex_revocation_marks_the_account_and_rotation_skips_it_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", codex_accounts)
  let _ = write(home, "config.json", codex_profiles)
  let tried = process.new_subject()
  let pool =
    codex.profile_pool(home, "rotate-session", "rotating", fn(client, _, _) {
      process.send(tried, client.connection.api_key)
      case client.connection.api_key {
        "codex-one" -> Error(codex_wire.refusal(401, "revoked"))
        _ -> Error(refusal.openai(500, "sibling answered"))
      }
    })
  let assert Ok(first) = pool.current()
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  drain(tried, []) |> should.equal(["codex-one", "codex-two"])
  // Pinned to, or rotating only through, the revoked account: it needs
  // sign-in, so nothing is left to use.
  list.each(["pinned", "last"], fn(profile) {
    let unavailable =
      codex.profile_pool(home, "unavailable", profile, plain_stream)
    unavailable.current() |> should.be_error
  })
  let assert Ok(second) = pool.current()
  pool.reject(second)
  // Account three is still saved but was never a member of this rotation.
  pool.current() |> should.be_error
  cleanup(root)
}

/// A compatible-endpoint stream for a pool whose stream reports no price here.
fn plain_stream(
  client: codex_wire.Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  codex_wire.stream(client, request, on_event)
}

pub fn codex_limit_summaries_only_offer_bound_accounts_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", codex_accounts)
  let _ = write(home, "config.json", codex_profiles)
  let body =
    "{\"error\":{\"type\":\"usage_limit_reached\",\"resets_in_seconds\":3600}}"
  list.each(["plain", "pinned"], fn(profile) {
    let pool = codex.profile_pool(home, "limits", profile, plain_stream)
    let assert Ok(first) = pool.current()
    pool.mark(first, limit_of(codex_wire.refusal(429, body)))
    |> should.equal(Some(rotation.Marked(types.Lasting, False)))
  })
  let rotating = codex.profile_pool(home, "limits", "rotating", plain_stream)
  let assert Ok(second) = rotating.current()
  second.client.connection.api_key |> should.equal("codex-two")
  rotating.mark(second, limit_of(codex_wire.refusal(429, body)))
  |> should.equal(Some(rotation.Marked(types.Lasting, False)))
  cleanup(root)
}

fn key_accounts(provider: String, a: String, b: String) -> String {
  "{\"accounts\":{\""
  <> provider
  <> "\":[{\"type\":\"key\",\"_albedo_account_id\":\"one\",\"apiKey\":\""
  <> a
  <> "\",\"endpoint\":\"http://127.0.0.1:1/a\",\"label\":\"first\",\"selected\":true},{\"type\":\"key\",\"_albedo_account_id\":\"two\",\"apiKey\":\""
  <> b
  <> "\",\"endpoint\":\"http://127.0.0.1:1/b\",\"label\":\"second\"}]}}"
}

fn rotating_config(provider: String) -> String {
  "{\"providers\":{\"rotating\":{\"extension\":\""
  <> provider
  <> "\",\"accountIds\":[\"one\",\"two\"],\"protocol\":\"chat_completions\"}}}"
}

fn api_key(connection: key_accounts.Connection) -> String {
  connection.client.api_key
}

pub fn openai_rotates_only_between_explicit_key_accounts_test() -> Nil {
  let #(root, _, home) = fixture()
  let first_key = "ka-" <> int.to_string(unique())
  let second_key = "kb-" <> int.to_string(unique())
  let _ = write(home, "config.json", rotating_config("openai"))
  let _ =
    write(home, "creds.json", key_accounts("openai", first_key, second_key))
  let tried = process.new_subject()
  let body =
    "{\"error\":{\"message\":\"Account billing exhausted.\",\"code\":\"Throttling.AllocationQuota\"}}"
  let pool =
    openai.pool(
      home,
      "rotating",
      "key-session",
      types.ChatCompletions,
      key_environment.empty(),
    )
  let assert Ok(first) = pool.current()
  first.client.api_key |> should.equal(first_key)
  first.client.base_url |> should.equal("http://127.0.0.1:1/a")
  rotation.stream(
    rotation.Pool(
      ..pool,
      stream: limited_stream(
        [first_key],
        refusal.openai(429, body),
        tried,
        api_key,
      ),
    ),
    first,
    albedo_openai.request("qwen3.8-max", [types.User("hi")]),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  drain(tried, []) |> should.equal([first_key, second_key])
  // The limited key waits its turn; the sibling keeps its own base url.
  let assert Ok(next) = pool.current()
  next.client.api_key |> should.equal(second_key)
  next.client.base_url |> should.equal("http://127.0.0.1:1/b")
  cleanup(root)
}

pub fn opencode_go_rotates_and_sends_session_header_test() -> Nil {
  let #(root, _, home) = fixture()
  let first_key = "go-a-" <> int.to_string(unique())
  let second_key = "go-b-" <> int.to_string(unique())
  let _ = write(home, "config.json", rotating_config("opencode-go"))
  let _ =
    write(
      home,
      "creds.json",
      key_accounts("opencode-go", first_key, second_key),
    )
  let tried = process.new_subject()
  let body =
    "{\"error\":{\"type\":\"UsageLimit\",\"message\":\"Rolling 5h usage limit reached\"}}"
  let pool =
    opencode_go.pool(home, "rotating", "go-session", key_environment.empty())
  let assert Ok(first) = pool.current()
  first.client.connection.api_key |> should.equal(first_key)
  first.client.connection.base_url |> should.equal("http://127.0.0.1:1/a")
  opencode_go_wire.headers(first.client)
  |> list.contains(#("x-opencode-session", "go-session"))
  |> should.be_true
  rotation.stream(
    rotation.Pool(
      ..pool,
      stream: limited_stream(
        [first_key],
        opencode_go_wire.refusal(429, body),
        tried,
        fn(client: opencode_go.Connection) { client.client.connection.api_key },
      ),
    ),
    first,
    albedo_openai.request("glm-5.3-flash", [types.User("hi")]),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  drain(tried, []) |> should.equal([first_key, second_key])
  let assert Ok(next) = pool.current()
  next.client.connection.api_key |> should.equal(second_key)
  next.client.connection.base_url |> should.equal("http://127.0.0.1:1/b")
  let pinned =
    "{\"providers\":{\"rotating\":{\"extension\":\"opencode-go\",\"accountId\":\"one\"}}}"
  let _ = write(home, "config.json", pinned)
  let fixed =
    opencode_go.pool(home, "rotating", "pinned", key_environment.empty())
  let assert Ok(fixed_first) = fixed.current()
  let assert Some(rotation.Marked(types.Lasting, False)) =
    fixed.mark(fixed_first, limit_of(opencode_go_wire.refusal(429, body)))
  cleanup(root)
}

pub fn opencode_go_plain_and_pinned_profiles_do_not_hop_test() -> Nil {
  let #(root, _, home) = fixture()
  let first_key = "go-fixed-" <> int.to_string(unique())
  let second_key = "go-unused-" <> int.to_string(unique())
  let _ =
    write(
      home,
      "creds.json",
      key_accounts("opencode-go", first_key, second_key),
    )
  let _ =
    write(
      home,
      "config.json",
      "{\"providers\":{\"pinned\":{\"extension\":\"opencode-go\",\"accountId\":\"one\"},\"plain\":{\"extension\":\"opencode-go\",\"apiKey\":\""
        <> first_key
        <> "\"},\"sibling\":{\"extension\":\"opencode-go\",\"apiKey\":\""
        <> second_key
        <> "\"}}}",
    )
  let body = "{\"error\":{\"type\":\"UsageLimit\"}}"
  list.each(["pinned", "plain"], fn(profile) {
    let tried = process.new_subject()
    let pool = opencode_go.pool(home, profile, profile, key_environment.empty())
    let assert Ok(first) = pool.current()
    first.client.connection.api_key |> should.equal(first_key)
    rotation.stream(
      rotation.Pool(
        ..pool,
        stream: limited_stream(
          [first_key],
          opencode_go_wire.refusal(429, body),
          tried,
          fn(client: opencode_go.Connection) {
            client.client.connection.api_key
          },
        ),
      ),
      first,
      request(),
      fn(_) { types.Continue },
      rotation.Budget(8, 0, no_wait, False),
      fn(_) { Nil },
    )
    |> should.equal(Error(opencode_go_wire.refusal(429, body)))
    drain(tried, []) |> should.equal([first_key])
    let assert Ok(again) = pool.current()
    again.client.connection.api_key |> should.equal(first_key)
  })
  cleanup(root)
}

pub fn opencode_go_missing_rotation_member_is_an_error_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "config.json", rotating_config("opencode-go"))
  let _ = write(home, "creds.json", "{\"accounts\":{\"opencode-go\":[]}}")
  let pool =
    opencode_go.pool(home, "rotating", "missing", key_environment.empty())
  pool.current() |> should.be_error
  cleanup(root)
}

pub fn opencode_go_oauth_account_sends_org_header_test() -> Nil {
  let #(root, _, home) = fixture()
  let token = "oauth-go-" <> int.to_string(unique())
  let _ =
    write(
      home,
      "config.json",
      "{\"providers\":{\"go\":{\"extension\":\"opencode-go\",\"protocol\":\"chat_completions\",\"model\":\"glm-5.3-flash\"}}}",
    )
  let _ =
    write(
      home,
      "creds.json",
      "{\"accounts\":{\"opencode-go\":[{\"type\":\"oauth\",\"access\":\""
        <> token
        <> "\",\"refresh\":\"ref-1\",\"expires\":9999999999999,\"accountId\":\"usr_1\",\"email\":\"dawn@example.com\",\"orgId\":\"org_42\",\"orgName\":\"Personal\"}]}}",
    )
  let pool =
    opencode_go.pool(home, "go", "go-oauth-session", key_environment.empty())
  let assert Ok(client) = pool.current()
  client.client.connection.api_key |> should.equal(token)
  let sent_headers = opencode_go_wire.headers(client.client)
  sent_headers
  |> list.contains(#("x-opencode-session", "go-oauth-session"))
  |> should.be_true
  sent_headers
  |> list.contains(#("x-opencode-org-id", "org_42"))
  |> should.be_true
  let assert [account] = auth_accounts.accounts(home, opencode_go.login())
  account.label |> should.equal("dawn@example.com · Personal")
  cleanup(root)
}

pub fn opencode_go_dispatches_each_model_family_to_its_wire_route_test() -> Nil {
  opencode_go_wire.route("glm-5.3-flash")
  |> should.equal(opencode_go_wire.ChatRoute)
  opencode_go_wire.route("qwen3.8-max")
  |> should.equal(opencode_go_wire.ChatRoute)
  opencode_go_wire.route("gpt-5.6-luna")
  |> should.equal(opencode_go_wire.ResponsesRoute)
  opencode_go_wire.route("grok-4.7")
  |> should.equal(opencode_go_wire.ResponsesRoute)
  opencode_go_wire.route("muse-spark-1.2-contributor")
  |> should.equal(opencode_go_wire.ResponsesRoute)
  opencode_go_wire.route("claude-haiku-5-5")
  |> should.equal(opencode_go_wire.MessagesRoute)
  opencode_go_wire.route("minimax-m2.7")
  |> should.equal(opencode_go_wire.MessagesRoute)
  opencode_go_wire.route("gemini-4-argon-contributor")
  |> should.equal(opencode_go_wire.GeminiRoute)

  let client =
    opencode_go_wire.client(
      "https://opencode.ai/zen/go/v1",
      "test-token",
      "sess-1",
      "org-1",
    )
  let req =
    types.Request(
      "gemini-4-argon-contributor",
      Some("be brief"),
      [types.User("hi")],
      [],
      Some(256),
      types.Options(..types.defaults, effort: Some(types.Low)),
    )
  let assert Ok(gem_ex) =
    opencode_go_wire.encode_gemini(
      client.connection,
      opencode_go_wire.headers(client),
      req,
    )
  gem_ex.url
  |> should.equal(
    "https://opencode.ai/inference/go/v1/models/gemini-4-argon-contributor:streamGenerateContent?alt=sse",
  )
  gem_ex.headers
  |> list.contains(#("x-opencode-org-id", "org-1"))
  |> should.be_true

  let reducer = gemini_stream.reducer()
  let assert Ok(#(reducer, _, None)) =
    reducer.feed(
      "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"pong\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":4,\"candidatesTokenCount\":1}}",
    )
  let assert Ok(turn) = reducer.finish()
  let assert [replay_item] = turn.output
  types.replay_protocol(replay_item) |> should.equal(types.ChatCompletions)

  // Replay that portable item into a Responses-routed model and a Messages-routed model.
  let follow_up =
    types.Request(
      "gpt-5.6-luna",
      None,
      [types.User("hi"), types.Replay(replay_item), types.User("again")],
      [],
      Some(128),
      types.defaults,
    )
  let assert Ok(resp_ex) =
    gateway.encode_responses(
      client.connection,
      opencode_go_wire.headers(client),
      follow_up,
    )
  resp_ex.url
  |> should.equal("https://opencode.ai/inference/go/v1/responses")

  let msg_req = types.Request(..follow_up, model: "claude-haiku-5-5")
  let assert Ok(msg_ex) =
    opencode_go_wire.encode_messages(
      client.connection,
      opencode_go_wire.headers(client),
      msg_req,
    )
  msg_ex.url
  |> should.equal("https://opencode.ai/inference/go/v1/messages")
}

/// Google's body for a suspended account, from oh-my-pi issue 18341.
const suspension =
  "{\"error\":{\"code\":403,\"message\":\"This service has been disabled in this account for violation of Terms of Service. Please submit an appeal to continue using this product.\",\"status\":\"PERMISSION_DENIED\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"TOS_VIOLATION\",\"domain\":\"cloudcode-pa.googleapis.com\",\"metadata\":{\"uiMessage\":\"true\",\"appeal_url\":\"https://forms.gle/hGzM9MEUv2azZsrb9\",\"appeal_url_link_text\":\"Submit Appeal\"}}]}}"

/// A suspended account leaves selection, discovery, quota reads and the
/// limit advice; once every account is suspended, selection fails without a
/// request.
pub fn antigravity_suspended_account_is_never_selected_again_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ = write(home, "creds.json", google_accounts)
  let assert Ok([one, _]) = antigravity_accounts.all(home)
  let connection = fn(snapshot, token, email) {
    antigravity.Connection(snapshot, antigravity.Access(token, "p", email))
  }
  let assert Some(message) =
    antigravity.explain(
      home,
      "",
      connection(one, "a1", "one@example.com"),
      antigravity_accounts.refusal(403, suspension),
    )
  message
  |> should.equal(
    "Google suspended Antigravity for one@example.com for a Terms of Service violation. albedo will not use it until you sign in again with /login after Google restores it; the next turn will use two@example.com. Google says: This service has been disabled in this account for violation of Terms of Service. Please submit an appeal to continue using this product. Appeal form: https://forms.gle/hGzM9MEUv2azZsrb9",
  )
  let assert Ok(chosen) =
    antigravity_accounts.select(home, "after-suspension", "", None)
  credentials.value(chosen).email |> should.equal("two@example.com")
  let assert Ok(discovered) = antigravity_accounts.discovery(home)
  discovered.email |> should.equal("two@example.com")
  antigravity_accounts.quota(home)
  |> list.map(fn(entry) { entry.0 })
  |> should.equal(["two@example.com"])
  let assert [listed_one, listed_two] =
    auth_accounts.accounts(home, antigravity.login(google()))
  listed_one.detail |> should.equal("suspended by Google")
  listed_two.detail |> should.equal("")

  // A 429 on the last account offers no suspended sibling.
  let assert Some(limit) =
    antigravity.explain(
      home,
      "",
      connection(chosen, "a2", "two@example.com"),
      antigravity_accounts.refusal(429, quota),
    )
  string.contains(limit, "one@example.com") |> should.be_false

  let assert Ok([_, two]) = antigravity_accounts.all(home)
  let assert Some(last) =
    antigravity.explain(
      home,
      "",
      connection(two, "a2", "two@example.com"),
      antigravity_accounts.refusal(403, suspension),
    )
  string.contains(last, "albedo will not use it until you sign in again")
  |> should.be_true
  string.contains(last, "next turn") |> should.be_false
  let assert Error(refused) =
    antigravity_accounts.select(home, "after-suspension", "", None)
  string.contains(refused, "no other Google account can take over")
  |> should.be_true
  cleanup(root)
}

fn google() -> antigravity.Endpoints {
  antigravity.Endpoints("http://127.0.0.1:1", "http://127.0.0.1:1", "")
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

@external(erlang, "albedo_skills_test_support", "fixture")
fn fixture() -> #(String, String, String)

@external(erlang, "albedo_skills_test_support", "write")
fn write(base: String, relative: String, content: String) -> String

@external(erlang, "albedo_skills_test_support", "cleanup")
fn cleanup(root: String) -> Nil

pub fn account_order_keeps_selected_limited_and_tied_deadlines_distinct_test() -> Nil {
  let entries = [
    accounts.Entry("limited-selected", "a", True, 300),
    accounts.Entry("open", "b", False, 0),
    accounts.Entry("selected", "c", True, 0),
    accounts.Entry("limited-first", "d", False, 200),
    accounts.Entry("limited-second", "e", False, 200),
  ]
  accounts.order(entries, "session", Some("b"), 100)
  |> should.equal([
    "selected",
    "open",
    "limited-first",
    "limited-second",
    "limited-selected",
  ])
  accounts.order(entries, "session", Some("a"), 100)
  |> should.equal([
    "selected",
    "open",
    "limited-first",
    "limited-second",
    "limited-selected",
  ])
  accounts.order([], "session", None, 100) |> should.equal([])
}

pub fn account_spreading_preserves_fnv1a_byte_hash_test() -> Nil {
  let entries =
    list.map([0, 1, 2, 3, 4, 5, 6], fn(value) {
      accounts.Entry(value, int.to_string(value), False, 0)
    })
  // FNV-1a over these bytes is 0x4F9F2CAB, including 32-bit overflow.
  accounts.order(entries, "hello", None, 0)
  |> should.equal([2, 3, 4, 5, 6, 0, 1])
}

fn native_order(
  scope: String,
  values: List(Dict(String, Dynamic)),
  session: String,
  identity: fn(Dict(String, Dynamic)) -> String,
) -> List(Dict(String, Dynamic)) {
  accounts.arrange(scope, values, session, identity, raw, None)
}

@external(erlang, "gleam_stdlib", "identity")
fn raw(account: Dict(String, Dynamic)) -> Dynamic

fn remember(scope: String, session: String, identity: String) -> Nil {
  accounts.remember(scope, session, identity)
}

pub fn native_order_only_reads_identity_for_usable_sticky_accounts_test() -> Nil {
  let account = dict.from_list([#("access", dynamic.string("unread token"))])
  let no_identity = fn(_) {
    panic as "this order does not need account identity"
  }
  native_order("identity-contract", [account], "unpinned", no_identity)
  |> should.equal([account])
  let _ = remember("identity-contract", "pinned", "chosen")
  let limited =
    dict.insert(
      account,
      "limitedUntil",
      dynamic.int(albedo_clock.system_ms() + 1_000_000),
    )
  native_order("identity-contract", [limited], "pinned", no_identity)
  |> should.equal([limited])
}

fn listed(
  rotation: credential_store.Rotation,
  scope: String,
  session: String,
  values: List(Dict(String, Dynamic)),
) -> List(String) {
  accounts.arrange_by(rotation, scope, values, session, name, raw, None)
  |> list.map(name)
}

fn name(account: Dict(String, Dynamic)) -> String {
  let assert Ok(value) = dict.get(account, "name")
  let assert Ok(name) = decode.run(value, decode.string)
  name
}

fn member(name: String) -> Dict(String, Dynamic) {
  dict.from_list([#("name", dynamic.string(name))])
}

fn limited_member(name: String, until: Int) -> Dict(String, Dynamic) {
  member(name) |> dict.insert("limitedUntil", dynamic.int(until))
}

/// Failover starts every new session on the first ready account, in list
/// order and whatever account is `selected`; a session stays where it was
/// given until that account is limited, then stays where it moved.
pub fn failover_starts_on_the_first_ready_account_and_keeps_the_session_test() -> Nil {
  let scope = "failover-" <> int.to_string(unique())
  let later = albedo_clock.system_ms() + 1_000_000
  let one = member("one")
  let two = member("two") |> dict.insert("selected", dynamic.bool(True))
  listed(credential_store.Failover, scope, "a", [one, two])
  |> should.equal(["one", "two"])
  listed(credential_store.Failover, scope, "b", [
    limited_member("one", later),
    two,
  ])
  |> should.equal(["two", "one"])
  remember(scope, "b", "two")
  // One is ready again: a new session starts there, session b stays on two.
  listed(credential_store.Failover, scope, "b", [one, two])
  |> should.equal(["two", "one"])
  listed(credential_store.Failover, scope, "c", [one, two])
  |> should.equal(["one", "two"])
}

/// Spread starts each new session on the ready account given out longest
/// ago, and never moves a session that still has its account.
pub fn spread_starts_each_new_session_on_the_next_account_test() -> Nil {
  let scope = "spread-" <> int.to_string(unique())
  let pool = [member("one"), member("two"), member("three")]
  let assign = fn(session) {
    let assert [first, ..] =
      listed(credential_store.Spread, scope, session, pool)
    remember(scope, session, first)
    first
  }
  list.map(["a", "b", "c", "d"], assign)
  |> should.equal(["one", "two", "three", "one"])
  // A session keeps its account on every later turn.
  assign("b") |> should.equal("two")
  assign("e") |> should.equal("two")
  // A limited account is passed over, and its session moves and stays.
  let later = albedo_clock.system_ms() + 1_000_000
  let limited = [member("one"), limited_member("two", later), member("three")]
  let assert ["three", "one", "two"] =
    listed(credential_store.Spread, scope, "b", limited)
  remember(scope, "b", "three")
  listed(credential_store.Spread, scope, "b", pool)
  |> list.first
  |> should.equal(Ok("three"))
}

/// A deleted or closed session gives its account back, and a signed-out
/// account loses its assignment stamp, so neither table outlives them.
pub fn forgetting_sessions_and_accounts_clears_their_entries_test() -> Nil {
  let scope = "forget-" <> int.to_string(unique())
  let session = "session-" <> int.to_string(unique())
  let pool = [member("one"), member("two")]
  remember(scope, session, "two")
  listed(credential_store.Failover, scope, session, pool)
  |> should.equal(["two", "one"])
  accounts.forget_session(session)
  listed(credential_store.Failover, scope, session, pool)
  |> should.equal(["one", "two"])
  // Two was given out last, so spread starts the next session on one; once
  // one is signed out and back, it counts as never given.
  remember(scope, "other-" <> session, "one")
  listed(credential_store.Spread, scope, "new-" <> session, pool)
  |> should.equal(["two", "one"])
  accounts.forget_account("one")
  listed(credential_store.Spread, scope, "new-" <> session, pool)
  |> should.equal(["one", "two"])
}

/// Every rotation leaves out an account that needs sign-in: a refused
/// renewal or an Antigravity suspension.
pub fn rotations_skip_accounts_that_need_sign_in_test() -> Nil {
  let scope = "signed-out-" <> int.to_string(unique())
  let refused =
    member("refused") |> dict.insert("needsSignIn", dynamic.bool(True))
  let suspended =
    member("suspended")
    |> dict.insert(
      "suspended",
      dynamic.properties([#(dynamic.string("reason"), dynamic.string("tos"))]),
    )
  list.each(
    [
      credential_store.Automatic,
      credential_store.Failover,
      credential_store.Spread,
      credential_store.First,
    ],
    fn(rotation) {
      listed(rotation, scope, "a", [refused, suspended, member("ready")])
      |> should.equal(["ready"])
    },
  )
}

// Header names follow Anthropic's rate-limit documentation, not captured
// responses.
pub fn claude_limit_reads_the_rejected_unified_windows_test() -> Nil {
  let now = 1_000_000_000
  let at = fn(seconds) { int.to_string(now / 1000 + seconds) }
  let five = #("anthropic-ratelimit-unified-5h-reset", at(3600))
  let seven = #("anthropic-ratelimit-unified-7d-reset", at(86_400))
  let rejected = #("anthropic-ratelimit-unified-status", "rejected")
  claude_accounts.limit_until(
    [
      rejected,
      #("anthropic-ratelimit-unified-5h-status", "rejected"),
      #("anthropic-ratelimit-unified-7d-status", "allowed"),
      five,
      seven,
    ],
    now,
  )
  |> should.equal(now + 3_600_000)
  claude_accounts.limit_until(
    [
      #("Anthropic-Ratelimit-Unified-Status", "rejected"),
      #("anthropic-ratelimit-unified-5h-status", "rejected"),
      #("anthropic-ratelimit-unified-7d-status", "rejected"),
      five,
      seven,
    ],
    now,
  )
  |> should.equal(now + 86_400_000)
  claude_accounts.limit_until(
    [rejected, #("anthropic-ratelimit-unified-reset", at(600))],
    now,
  )
  |> should.equal(now + 600_000)
  // A reset already past is no reset; retry-after, then a minute, follow.
  claude_accounts.limit_until(
    [
      rejected,
      #("anthropic-ratelimit-unified-reset", at(-5)),
      #("retry-after", "30"),
    ],
    now,
  )
  |> should.equal(now + 30_000)
  claude_accounts.limit_until([], now) |> should.equal(now + 60_000)
}

fn claude_login() -> oauth.Login {
  let assert Ok(login) =
    list.find_map(claude.extension().plugins, fn(plugin) {
      case plugin {
        extension.LoginPlugin(login) -> Ok(login)
        _ -> Error(Nil)
      }
    })
  login
}

/// A Claude sign-in as its exchange stores it, for a subscription.
fn claude_credential(
  token: String,
  subscriber: claude_accounts.Subscriber,
) -> Dynamic {
  let field = fn(name, value) {
    option.map(value, fn(text) { #(dynamic.string(name), dynamic.string(text)) })
  }
  [
    Some(#(dynamic.string("type"), dynamic.string("oauth"))),
    Some(#(dynamic.string("access"), dynamic.string("a-" <> token))),
    Some(#(dynamic.string("refresh"), dynamic.string("r-" <> token))),
    Some(#(dynamic.string("expires"), dynamic.int(9_999_999_999_999))),
    field(
      "accountId",
      Some(option.unwrap(
        claude_accounts.subscription_identity(subscriber),
        "fp-" <> token,
      )),
    ),
    field("email", subscriber.email),
    field("plan", subscriber.plan),
    field("accountUuid", subscriber.account),
    field("organizationUuid", subscriber.organization),
    field("organizationName", subscriber.organization_name),
  ]
  |> option.values
  |> dynamic.properties
}

fn claude_sign_in(creds: Dynamic, credential: Dynamic) -> #(String, Dynamic) {
  let login = claude_login()
  auth_accounts.signed_in(
    creds,
    login.store,
    credential,
    login.account,
    login.account(credential).id,
    "claude",
  )
}

fn claude_labels(creds: Dynamic) -> List(#(String, String)) {
  let assert Ok(creds) = credential_store.object(creds)
  let assert Ok(saved) =
    dict.get(creds, "accounts") |> result.try(credential_store.object)
  credential_store.values(saved, "anthropic")
  |> list.map(fn(value) {
    let assert Ok(id) = credential_store.text(value, "_albedo_account_id")
    let assert Ok(label) = credential_store.text(value, "label")
    #(id, label)
  })
}

/// One Claude login belongs to a personal and a team organization on one
/// email: two accounts, the second told apart by its organization. A legacy
/// sign-in named by its token is replaced in place once it has learnt its
/// subscription, keeping its id and label.
pub fn claude_accounts_are_an_account_in_an_organization_test() -> Nil {
  let assert Ok(found) =
    claude_accounts.parse_subscriber(<<
      "{\"account\":{\"uuid\":\"acct\",\"email\":\"you@example.com\",\"has_claude_max\":true},\"organization\":{\"uuid\":\"org-team\",\"name\":\"Team Co\"}}":utf8,
    >>)
  found
  |> should.equal(claude_accounts.Subscriber(
    Some("acct"),
    Some("org-team"),
    Some("Team Co"),
    Some("you@example.com"),
    Some("Max"),
  ))
  let personal =
    claude_accounts.Subscriber(
      ..found,
      organization: Some("org-me"),
      organization_name: Some("Personal"),
    )
  // A legacy row: named by its token, with its subscription recorded since.
  let legacy =
    claude_credential(
      "old",
      claude_accounts.Subscriber(..personal, account: None, organization: None),
    )
  let assert Ok(legacy) = credential_store.object(legacy)
  let legacy =
    legacy
    |> dict.insert("accountUuid", dynamic.string("acct"))
    |> dict.insert("organizationUuid", dynamic.string("org-me"))
  let #(old, creds) =
    claude_sign_in(dynamic.properties([]), credential_store.to_dynamic(legacy))
  let #(team, creds) = claude_sign_in(creds, claude_credential("team", found))
  { old != team } |> should.be_true
  claude_labels(creds)
  |> should.equal([
    #(old, "you@example.com"),
    #(team, "you@example.com · Team Co"),
  ])
  // Signing in to the personal organization again replaces the legacy row.
  let #(again, creds) =
    claude_sign_in(creds, claude_credential("new", personal))
  again |> should.equal(old)
  claude_labels(creds)
  |> should.equal([
    #(old, "you@example.com"),
    #(team, "you@example.com · Team Co"),
  ])
}

/// A quota report with a spent window marks the Claude account until it
/// resets, so selection passes over it before a request is refused.
pub fn claude_quota_heal_marks_a_spent_account_test() -> Nil {
  let #(root, _, home) = fixture()
  let account = fn(id) {
    "{\"type\":\"oauth\",\"access\":\"a-"
    <> id
    <> "\",\"refresh\":\"r-"
    <> id
    <> "\",\"expires\":9999999999999,\"accountId\":\""
    <> id
    <> "\"}"
  }
  let _ =
    write(
      home,
      "creds.json",
      "{\"accounts\":{\"anthropic\":["
        <> account("c1")
        <> ","
        <> account("c2")
        <> "]}}",
    )
  let session = "heal-" <> int.to_string(unique())
  let picked = fn() {
    let assert Ok(stored) = claude_accounts.select(home, session, "")
    credentials.value(stored).account_id
  }
  let reset = albedo_clock.system_ms() + 3_600_000
  let limit = fn(used) {
    usage_feed.Limit(
      "five_hour",
      "5h",
      Some(used),
      None,
      None,
      Some(reset),
      None,
      "ok",
    )
  }
  // Room left marks nothing.
  claude_accounts.heal(home, "c1", [limit(40.0)])
  claude_accounts.heal(home, "c1", [limit(100.0)])
  // A new session starts on the account with room.
  picked() |> should.equal(Some("c2"))
  let assert Ok(values) =
    credentials.accounts(home, "anthropic", claude_accounts.decoder())
  let assert [one, two] = values
  credentials.until(one, None) |> should.equal(reset)
  credentials.until(two, None) |> should.equal(0)
  cleanup(root)
}

/// A pool over two tokens where a rejection makes `current` sign in afresh,
/// recording every attempt.
fn renewing_pool(
  tried: process.Subject(String),
  answer: fn(String) -> Result(types.Turn, types.Error),
  renews: Bool,
) -> rotation.Pool(String) {
  let rejected = process.new_subject()
  rotation.Pool(
    current: fn() {
      case process.receive(rejected, 0), renews {
        Ok(_), True -> Ok("fresh")
        _, _ -> Ok("stale")
      }
    },
    mark: fn(_, _) { None },
    same: fn(a, b) { a == b },
    stream: fn(account, _, _) {
      process.send(tried, account)
      answer(account)
    },
    reject: fn(account) { process.send(rejected, account) },
  )
}

fn renew(pool: rotation.Pool(String)) -> Result(types.Turn, types.Error) {
  rotation.stream(
    pool,
    "stale",
    request(),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
}

pub fn a_refused_credential_is_renewed_and_retried_once_test() -> Nil {
  let tried = process.new_subject()
  let answer = fn(account) {
    case account {
      "stale" -> Error(refusal.openai(401, "expired"))
      _ -> Error(refusal.openai(500, "fresh answered"))
    }
  }
  renewing_pool(tried, answer, True)
  |> renew
  |> should.equal(Error(refusal.openai(500, "fresh answered")))
  drain(tried, []) |> should.equal(["stale", "fresh"])
}

pub fn a_credential_that_cannot_be_renewed_fails_at_once_test() -> Nil {
  let tried = process.new_subject()
  renewing_pool(tried, fn(_) { Error(refusal.openai(401, "bad key")) }, False)
  |> renew
  |> should.equal(Error(refusal.openai(401, "bad key")))
  drain(tried, []) |> should.equal(["stale"])
}

pub fn a_renewed_credential_refused_again_is_not_retried_test() -> Nil {
  let tried = process.new_subject()
  renewing_pool(tried, fn(_) { Error(refusal.openai(401, "revoked")) }, True)
  |> renew
  |> should.equal(Error(refusal.openai(401, "revoked")))
  drain(tried, []) |> should.equal(["stale", "fresh"])
}
