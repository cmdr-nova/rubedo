// OAuth callback races, state validation, and fixed-port contention are timing-sensitive and cannot be scripted as an E2E model turn.
import albedo/harness/sdk/auth_accounts
import albedo/harness/sdk/http_api
import albedo/harness/sdk/key_environment
import albedo/harness/sdk/oauth
import albedo/harness/sdk/oauth_flows
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri

fn fake(callback: oauth.Callback) -> oauth.Login {
  oauth.Login(
    "fake",
    "add fake account",
    "",
    oauth.Model,
    "fake-accounts",
    callback,
    fn(grant) {
      Ok(
        "https://auth.example/authorize?"
        <> uri.query_to_string([
          #("redirect_uri", grant.redirect),
          #("state", grant.state),
        ]),
      )
    },
    fn(_grant, code, progress) {
      progress("provisioning " <> code)
      case code {
        "bad" -> Error("exchange rejected")
        _ ->
          Ok(
            dict.from_list([
              #("type", dynamic.string("oauth")),
              #("access", dynamic.string("access-" <> code)),
              #("email", dynamic.string(code <> "@example.com")),
            ]),
          )
      }
    },
    fn(credential) {
      let email =
        decode.run(credential, decode.at(["email"], decode.string))
        |> result.unwrap("")
      let selected =
        decode.run(credential, decode.at(["selected"], decode.bool))
        |> result.unwrap(False)
      oauth.Account(email, email, "fake account", selected)
    },
    None,
  )
}

fn ephemeral() -> oauth.Login {
  fake(oauth.Callback("127.0.0.1", 0, "/cb", False))
}

fn query(url: String) -> List(#(String, String)) {
  let assert Ok(parsed) = uri.parse(url)
  let assert Ok(pairs) = uri.parse_query(option.unwrap(parsed.query, ""))
  pairs
}

fn start(
  flows: oauth_flows.Service,
  home: String,
  login: oauth.Login,
) -> #(String, String) {
  let id = identity()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "fake",
      Some(login),
      None,
      "{\"provider\":\"fake\"}",
    )
  #(id, flow)
}

fn field(flow: String, key: String) -> String {
  let assert Ok(value) =
    json.parse(flow, decode.field(key, decode.string, decode.success))
  value
}

fn failure(flow: String) -> #(String, String) {
  let assert Ok(value) =
    json.parse(
      flow,
      decode.at(["failure"], {
        use code <- decode.field("code", decode.string)
        use detail <- decode.field("detail", decode.string)
        decode.success(#(code, detail))
      }),
    )
  value
}

fn settle(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
  attempts: Int,
) -> String {
  let assert Ok(flow) = oauth_flows.get_identified(flows, home, id, [login])
  case field(flow, "state"), attempts {
    "waiting", n | "exchanging", n if n > 0 -> {
      process.sleep(20)
      settle(flows, home, id, login, n - 1)
    }
    _, _ -> flow
  }
}

pub fn a_pasted_redirect_races_the_callback_test() -> Nil {
  let #(root, _, home) = fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let assert Ok(state) = list.key_find(query(field(flow, "url")), "state")
  let assert Ok(_) =
    oauth_flows.input_identified(
      flows,
      home,
      id,
      http_api.etag(flow),
      "http://127.0.0.1:9/cb?code=cy&state=" <> state,
      [login],
    )
  let complete = settle(flows, home, id, login, 100)
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "cy@example.com"
  // Terminal outcome remains durable after the flow process has stopped.
  let assert Ok(retained) = oauth_flows.get_identified(flows, home, id, [login])
  assert retained == complete
  let assert Ok(snapshot) =
    auth_accounts.auth_snapshot(home, [login], key_environment.empty())
  let assert Ok([provider_kind]) =
    json.parse(
      snapshot,
      decode.at(["providers"], decode.list(decode.at(["kind"], decode.string))),
    )
  assert provider_kind == "model"
  let assert Ok([account_kind]) =
    json.parse(
      snapshot,
      decode.at(["accounts"], decode.list(decode.at(["kind"], decode.string))),
    )
  assert account_kind == "model"
  cleanup(root)
}

pub fn a_pasted_code_for_another_attempt_is_rejected_test() -> Nil {
  let #(root, _, home) = fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let assert Ok(_) =
    oauth_flows.input_identified(
      flows,
      home,
      id,
      http_api.etag(flow),
      "cy#not-this-state",
      [
        login,
      ],
    )
  let failed = settle(flows, home, id, login, 100)
  assert field(failed, "state") == "failed"
  assert failure(failed)
    == #("sign_in_failed", "Provider authorization failed.")
  assert auth_accounts.accounts(home, login) == []
  cleanup(root)
}

fn device_login() -> oauth.Login {
  oauth.Login(
    "fake-device",
    "add fake device account",
    "device code",
    oauth.Model,
    "fake-device",
    oauth.Device(fn() {
      Ok(
        #(
          "https://auth.example/device?user_code=ABCD-1234",
          "Confirm code ABCD-1234 in your browser and select Authorize.",
          fn(progress) {
            progress("Waiting for authorization…")
            process.sleep(30)
            Ok(
              dict.from_list([
                #("type", dynamic.string("oauth")),
                #("access", dynamic.string("device-access")),
                #("email", dynamic.string("device@example.com")),
              ]),
            )
          },
        ),
      )
    }),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("unused") },
    fn(credential) {
      let email =
        decode.run(credential, decode.at(["email"], decode.string))
        |> result.unwrap("")
      oauth.Account(email, email, "fake device account", False)
    },
    None,
  )
}

pub fn a_device_code_flow_publishes_instructions_and_completes_test() -> Nil {
  let #(root, _, home) = fixture()
  let flows = service()
  let login = device_login()
  let id = identity()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "fake-device",
      Some(login),
      None,
      "{\"provider\":\"fake-device\"}",
    )
  assert field(flow, "url") == "https://auth.example/device?user_code=ABCD-1234"
  assert string.contains(field(flow, "instructions"), "ABCD-1234")
  let complete = settle(flows, home, id, login, 100)
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "device@example.com"
  cleanup(root)
}

pub fn a_busy_fixed_port_fails_instead_of_moving_test() -> Nil {
  let taken = occupy(0)
  let port = taken.1
  let #(root, _, home) = fixture()
  let flows = service()
  let fixed = fake(oauth.Callback("127.0.0.1", port, "/cb", True))
  let #(_, failed) = start(flows, home, fixed)
  assert field(failed, "state") == "failed"
  assert string.contains(failure(failed).1, "callback listener")
  let login = fake(oauth.Callback("127.0.0.1", port, "/cb", False))
  let #(id, flow) = start(flows, home, login)
  let assert Ok(redirect) =
    list.key_find(query(field(flow, "url")), "redirect_uri")
  assert !string.contains(redirect, ":" <> int_to_string(port) <> "/")
  let assert Ok(cancelled) =
    oauth_flows.cancel_identified(flows, home, id, [login])
  assert field(cancelled, "state") == "cancelled"
  release(taken)
  cleanup(root)
}

pub fn the_browser_gets_its_page_when_the_callback_completes_test() -> Nil {
  let #(root, _, home) = fixture()
  let flows = service()
  let login = ephemeral()
  let #(id, flow) = start(flows, home, login)
  let pairs = query(field(flow, "url"))
  let assert Ok(redirect) = list.key_find(pairs, "redirect_uri")
  let assert Ok(state) = list.key_find(pairs, "state")
  let base = case string.split_once(redirect, "/cb") {
    Ok(#(base, _)) -> base
    Error(Nil) -> panic as "redirect has no callback path"
  }
  assert fetch(base <> "/elsewhere") == #(404, page("Not found."))
  // The callback ends the flow, which closes its listener; the browser
  // still gets the whole page.
  assert fetch(redirect <> "?code=cb&state=" <> state)
    == #(
      200,
      page(
        "Authentication completed. You can close this window and return to albedo.",
      ),
    )
  let complete = settle(flows, home, id, login, 100)
  assert field(complete, "state") == "complete"
  let assert [account] = auth_accounts.accounts(home, login)
  assert account.label == "cb@example.com"
  // The listener closed with the flow.
  assert fetch(redirect).0 == 0
  cleanup(root)
}

pub fn starting_and_cancelling_sign_ins_creates_no_atoms_test() -> Nil {
  let #(root, _, home) = fixture()
  let flows = service()
  let login = ephemeral()
  // Load every module a cycle uses before counting.
  cycle(flows, home, login)
  let before = atom_count()
  list.each(list.repeat(Nil, 50), fn(_) { cycle(flows, home, login) })
  assert atom_count() == before
  cleanup(root)
}

fn cycle(flows: oauth_flows.Service, home: String, login: oauth.Login) -> Nil {
  let #(id, _) = start(flows, home, login)
  let assert Ok(cancelled) =
    oauth_flows.cancel_identified(flows, home, id, [login])
  assert field(cancelled, "state") == "cancelled"
}

fn page(text: String) -> String {
  "<!doctype html><meta charset=utf-8><title>albedo</title><p>"
  <> text
  <> "</p>"
}

type SystemInfo {
  AtomCount
}

fn atom_count() -> Int {
  system_info(AtomCount)
}

@external(erlang, "erlang", "system_info")
fn system_info(item: SystemInfo) -> Int

@external(erlang, "albedo_oauth_test_support", "fetch")
fn fetch(url: String) -> #(Int, String)

/// A sign-in service of its own for one test.
fn service() -> oauth_flows.Service {
  let assert Ok(service) = oauth_flows.start()
  service
}

@external(erlang, "albedo_oauth_test_support", "identity")
fn identity() -> String

@external(erlang, "erlang", "integer_to_binary")
fn int_to_string(value: Int) -> String

@external(erlang, "albedo_oauth_test_support", "occupy")
fn occupy(port: Int) -> #(dynamic.Dynamic, Int)

@external(erlang, "albedo_oauth_test_support", "release")
fn release(taken: #(dynamic.Dynamic, Int)) -> Nil

@external(erlang, "albedo_skills_test_support", "fixture")
fn fixture() -> #(String, String, String)

@external(erlang, "albedo_skills_test_support", "cleanup")
fn cleanup(root: String) -> Nil
