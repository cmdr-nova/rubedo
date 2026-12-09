import albedo_ext_macos_messages/config
import albedo_ext_macos_messages/guard
import albedo_ext_macos_messages/target
import albedo_property
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn phone_formatting_matches_direct_chats_only_property_test() -> Nil {
  let digits_gen =
    qcheck.list_from(qcheck.bounded_int(0, 9))
    |> qcheck.map(fn(xs) {
      let padded = list.append(xs, [5, 5, 5, 1, 2, 3, 4, 5, 6, 7])
      list.take(padded, 10)
      |> list.map(int.to_string)
      |> string.concat
    })
  let format_gen = qcheck.bounded_int(0, 2)
  let case_gen = qcheck.tuple2(digits_gen, format_gen)

  use #(digits, fmt) <- albedo_property.run(120, case_gen)
  let assert Ok(allowed) = target.parse("+1" <> digits)
  let formatted = case fmt {
    0 -> "+1" <> digits
    1 -> "1" <> digits
    _ -> digits
  }
  assert target.matches_chat(
    allowed,
    "iMessage;-;" <> formatted,
    formatted,
    False,
  )
  // Direct handle allowlist must NEVER authorize a group chat.
  assert !target.matches_chat(allowed, "iMessage;+;chat123456", formatted, True)
}

pub fn scope_policy_enforces_read_and_send_boundaries_property_test() -> Nil {
  let read_gen =
    qcheck.from_generators(qcheck.return(config.ReadAllowlist), [
      qcheck.return(config.ReadDirect),
      qcheck.return(config.ReadAll),
    ])
  let send_gen =
    qcheck.from_generators(qcheck.return(config.SendDisabled), [
      qcheck.return(config.SendAllowlist),
      qcheck.return(config.SendDirect),
      qcheck.return(config.SendAll),
    ])
  let gen = qcheck.tuple2(read_gen, send_gen)

  let assert Ok(alice) = target.parse("+15551234567")
  let assert Ok(group_allowed) = target.parse("iMessage;+;chat111")
  let allow = dict.from_list([#("alice", alice), #("family", group_allowed)])

  use #(read_scope, send_scope) <- albedo_property.run(60, gen)
  let cfg =
    config.Config(
      read_scope:,
      send_scope:,
      allow_read: allow,
      allow_send: allow,
      max_messages: 50,
      max_sends_per_hour: 20,
      database_path: None,
      address_book_path: None,
    )

  // Read policy checks:
  assert config.chat_readable(
    cfg,
    "iMessage;-;+15551234567",
    "+15551234567",
    False,
  )
  assert config.chat_readable(cfg, "iMessage;+;chat111", "chat111", True)
  assert config.chat_readable(
      cfg,
      "iMessage;-;+15559999999",
      "+15559999999",
      False,
    )
    == { read_scope != config.ReadAllowlist }
  assert config.chat_readable(cfg, "iMessage;+;chat999", "chat999", True)
    == { read_scope == config.ReadAll }

  // Send policy checks:
  let send_alice = config.resolve_send_target(cfg, "alice", None)
  let send_stranger = config.resolve_send_target(cfg, "+15559999999", None)
  let send_other_group =
    config.resolve_send_target(cfg, "iMessage;+;chat999", None)

  case send_scope {
    config.SendDisabled -> {
      let assert Error(_) = send_alice
      let assert Error(_) = send_stranger
      let assert Error(_) = send_other_group
      Nil
    }
    config.SendAllowlist -> {
      assert send_alice == Ok(config.ToHandle("+15551234567", None))
      let assert Error(_) = send_stranger
      let assert Error(_) = send_other_group
      Nil
    }
    config.SendDirect -> {
      assert send_alice == Ok(config.ToHandle("+15551234567", None))
      assert send_stranger == Ok(config.ToHandle("+15559999999", None))
      let assert Error(_) = send_other_group
      Nil
    }
    config.SendAll -> {
      assert send_alice == Ok(config.ToHandle("+15551234567", None))
      assert send_stranger == Ok(config.ToHandle("+15559999999", None))
      assert send_other_group == Ok(config.ToChat("iMessage;+;chat999"))
      Nil
    }
  }
}

pub fn bare_group_id_is_refused_for_send_test() -> Nil {
  let assert Ok(group_id) = target.parse("chat999")
  let assert Ok(hex_group) = target.parse("0123456789abcdef0123456789abcdef")
  let assert Ok(short_code) = target.parse("22000")
  let assert Ok(any_group) =
    target.parse("any;+;0123456789abcdef0123456789abcdef")
  let assert Ok(any_direct) = target.parse("any;-;+15551234567")
  let assert Ok(imsg_direct) = target.parse("iMessage;-;+15551234567")
  let cfg =
    config.Config(
      read_scope: config.ReadAllowlist,
      send_scope: config.SendAllowlist,
      allow_read: dict.from_list([
        #("team", group_id),
        #("hex", hex_group),
        #("alerts", short_code),
      ]),
      allow_send: dict.from_list([
        #("team", group_id),
        #("hex", hex_group),
        #("hex_guid", any_group),
        #("any_dm", any_direct),
        #("imsg_dm", imsg_direct),
        #("alerts", short_code),
      ]),
      max_messages: 50,
      max_sends_per_hour: 20,
      database_path: None,
      address_book_path: None,
    )
  assert config.resolve_read_target(cfg, "team")
    == Ok(config.ByGroupId("chat999"))
  assert config.resolve_read_target(cfg, "hex")
    == Ok(config.ByGroupId("0123456789abcdef0123456789abcdef"))
  assert config.resolve_read_target(cfg, "alerts")
    == Ok(config.ByHandle("22000"))
  let assert Error(_) = config.resolve_send_target(cfg, "team", None)
  let assert Error(_) = config.resolve_send_target(cfg, "hex", None)
  assert config.resolve_send_target(cfg, "hex_guid", None)
    == Ok(config.ToChat("any;+;0123456789abcdef0123456789abcdef"))
  assert config.resolve_send_target(cfg, "any_dm", None)
    == Ok(config.ToHandle("+15551234567", None))
  assert config.resolve_send_target(cfg, "imsg_dm", None)
    == Ok(config.ToHandle("+15551234567", Some("iMessage")))
  assert config.resolve_send_target(cfg, "alerts", Some("RCS"))
    == Ok(config.ToHandle("22000", Some("RCS")))
  Nil
}

type Op {
  SendOk(dt_ms: Int, key: Option(String), body: String)
  SendDefiniteFail(dt_ms: Int, key: Option(String), body: String)
  SendUncertainFail(dt_ms: Int, key: Option(String), body: String)
}

type ModelOutcome {
  MOk(String)
  MCached(String)
  MConflict
  MUncertain
  MRateLimited
}

pub fn guard_matches_reference_model_property_test() -> Nil {
  let key_gen =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some("k1")),
      qcheck.return(Some("k2")),
    ])
  let body_gen =
    qcheck.from_generators(qcheck.return("hello"), [
      qcheck.return("other"),
    ])
  let dt_gen =
    qcheck.from_generators(qcheck.bounded_int(0, 60_000), [
      qcheck.return(guard.window_ms + 1),
    ])
  let op_gen =
    qcheck.map4(
      qcheck.bounded_int(0, 2),
      dt_gen,
      key_gen,
      body_gen,
      fn(kind, dt, key, body) {
        case kind {
          0 -> SendOk(dt, key, body)
          1 -> SendDefiniteFail(dt, key, body)
          _ -> SendUncertainFail(dt, key, body)
        }
      },
    )
  let seq_gen =
    qcheck.tuple2(
      qcheck.bounded_int(1, 5),
      albedo_property.sequence([#(1, op_gen)], 1, 25),
    )

  use #(limit, ops) <- albedo_property.run(100, seq_gen)
  let _ =
    list.fold(ops, #(0, guard.empty(), [], dict.new()), fn(acc, op) {
      step_guard_model(limit, acc, op)
    })
  Nil
}

type ModelState =
  #(
    Int,
    guard.State,
    List(Int),
    dict.Dict(String, #(String, Result(String, Nil))),
  )

fn step_guard_model(limit: Int, acc: ModelState, op: Op) -> ModelState {
  let #(now, state, model_sends, model_keys) = acc
  let #(dt, key, body) = op_parts(op)
  let now = now + dt
  let active = list.filter(model_sends, fn(t) { t > now - guard.window_ms })
  let #(next_state, decision) =
    guard.reserve(state, now, limit, "s1", key, body)
  let expected = expected_outcome(limit, active, model_keys, key, body)
  apply_model_outcome(
    expected,
    decision,
    op,
    now,
    next_state,
    active,
    model_keys,
  )
}

fn op_parts(op: Op) -> #(Int, Option(String), String) {
  case op {
    SendOk(dt, key, body)
    | SendDefiniteFail(dt, key, body)
    | SendUncertainFail(dt, key, body) -> #(dt, key, body)
  }
}

fn expected_outcome(
  limit: Int,
  active: List(Int),
  model_keys: dict.Dict(String, #(String, Result(String, Nil))),
  key: Option(String),
  body: String,
) -> ModelOutcome {
  let check_rate = fn() {
    case list.length(active) >= limit {
      True -> MRateLimited
      False -> MOk(body)
    }
  }
  case key {
    None -> check_rate()
    Some(k) ->
      case dict.get(model_keys, k) {
        Ok(#(saved_body, Ok(tag))) if saved_body == body -> MCached(tag)
        Ok(#(saved_body, Error(_))) if saved_body == body -> MUncertain
        Ok(_) -> MConflict
        Error(_) -> check_rate()
      }
  }
}

fn apply_model_outcome(
  expected: ModelOutcome,
  decision: guard.Reservation,
  op: Op,
  now: Int,
  next_state: guard.State,
  active: List(Int),
  model_keys: dict.Dict(String, #(String, Result(String, Nil))),
) -> ModelState {
  case expected, decision {
    MCached(tag), guard.Cached(receipt) -> {
      assert json.to_string(receipt) == json.to_string(json.string(tag))
      #(now, next_state, active, model_keys)
    }
    MUncertain, guard.PreviousUncertain(_) -> #(
      now,
      next_state,
      active,
      model_keys,
    )
    MConflict, guard.KeyConflict -> #(now, next_state, active, model_keys)
    MRateLimited, guard.RateLimited(_) -> #(now, next_state, active, model_keys)
    MOk(_), guard.Proceed(slot) ->
      apply_proceed(op, now, next_state, active, model_keys, slot)
    _, _ -> panic as "guard diverged from reference model"
  }
}

fn apply_proceed(
  op: Op,
  now: Int,
  next_state: guard.State,
  active: List(Int),
  model_keys: dict.Dict(String, #(String, Result(String, Nil))),
  slot: Int,
) -> ModelState {
  case op {
    SendOk(_, key, body) -> {
      let tag = body <> "@" <> int.to_string(now)
      let committed =
        guard.commit(next_state, "s1", key, body, json.string(tag))
      let next_keys = record_model_key(model_keys, key, #(body, Ok(tag)))
      #(now, committed, [now, ..active], next_keys)
    }
    SendDefiniteFail(_, key, _) -> {
      let released = guard.release(next_state, "s1", key, slot)
      #(now, released, active, model_keys)
    }
    SendUncertainFail(_, key, body) -> {
      let failed = guard.fail_uncertain(next_state, "s1", key, body, "timeout")
      let next_keys = record_model_key(model_keys, key, #(body, Error(Nil)))
      #(now, failed, [now, ..active], next_keys)
    }
  }
}

fn record_model_key(
  model_keys: dict.Dict(String, #(String, Result(String, Nil))),
  key: Option(String),
  entry: #(String, Result(String, Nil)),
) -> dict.Dict(String, #(String, Result(String, Nil))) {
  case key {
    Some(k) -> dict.insert(model_keys, k, entry)
    None -> model_keys
  }
}
