//// Changing the pairing addresses must not lose a concurrent edit, change a
//// field the caller did not name, or leave the companion on an old relay:
//// a change from a stale tag changes nothing; one from the current tag sets
//// exactly the named fields, and `Reset` restores the default; the
//// companion restarts, dropping the open invitation, exactly when pairing is
//// on and the relay in effect moves; and the tag changes whenever an address
//// in effect does. Equivalent spellings of one relay, saved, set, or from
//// `ALBEDO_IROH_RELAY`, are one relay: the same tag, no restart, and the
//// open invitation kept. The tag also covers where a reset relay goes, so
//// a change read under another `ALBEDO_IROH_RELAY` is refused.
//// `pairing.configure` is pure, so this is checked there.

import albedo/lifecycle/pairing.{type Change, Keep, Reset, Set}
import albedo/refusal
import albedo/storage/iroh_grants.{Grants}
import albedo_property
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

type Observed {
  Current
  /// The tag of the addresses as they would be with these saved values.
  Older(web_url: Option(String), relay: Option(String))
  /// The tag of the same saved addresses read under another
  /// `ALBEDO_IROH_RELAY`, as before a restart that changed it.
  Restarted(environment: String)
  Text(String)
}

type Case {
  Case(
    enabled: Bool,
    web_url: Option(String),
    relay: Option(String),
    environment: String,
    open: Bool,
    observed: Observed,
    web_change: Change,
    relay_change: Change,
  )
}

fn pick(first: a, rest: List(a)) -> qcheck.Generator(a) {
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn web() -> qcheck.Generator(String) {
  pick(pairing.default_web_url, ["https://web.example", "http://localhost:8080"])
}

fn relay() -> qcheck.Generator(String) {
  pick(pairing.default_relay, [
    "https://r.example/", "https://r.example", "https://R.Example:443/",
    "https://env.example/", "https://ENV.example:443", "https://127.0.0.1./",
    "https://127.0.0.1",
  ])
}

/// The one spelling of each relay the generators use, as the companion
/// reports it. An unusable environment value stays as written.
fn spelled(relay: String) -> String {
  case relay {
    "https://r.example/" | "https://r.example" | "https://R.Example:443/" ->
      "https://r.example/"
    "https://env.example"
    | "https://env.example/"
    | "https://ENV.example:443" -> "https://env.example/"
    "https://127.0.0.1./" | "https://127.0.0.1" -> "https://127.0.0.1/"
    "not a relay" -> "not a relay"
    relay if relay == pairing.default_relay -> relay
    _ -> panic as { "unexpected relay " <> relay }
  }
}

fn change(value: qcheck.Generator(String)) -> qcheck.Generator(Change) {
  qcheck.from_weighted_generators(#(2, qcheck.return(Keep)), [
    #(1, qcheck.return(Reset)),
    #(3, qcheck.map(value, Set)),
  ])
}

fn observed() -> qcheck.Generator(Observed) {
  qcheck.from_weighted_generators(#(4, qcheck.return(Current)), [
    #(
      2,
      qcheck.map2(qcheck.option_from(web()), qcheck.option_from(relay()), Older),
    ),
    #(1, qcheck.map(pick("", ["*", "\"x\""]), Text)),
    #(1, qcheck.map(environment(), Restarted)),
  ])
}

fn environment() -> qcheck.Generator(String) {
  pick("", [
    "https://env.example", "https://env.example/", "https://ENV.example:443",
    "https://127.0.0.1./", "not a relay",
  ])
}

fn case_() -> qcheck.Generator(Case) {
  use #(enabled, web_url, relay_saved, environment) <- qcheck.bind(
    qcheck.tuple4(
      qcheck.bool(),
      qcheck.option_from(web()),
      qcheck.option_from(relay()),
      environment(),
    ),
  )
  use #(open, observed, web_change, relay_change) <- qcheck.map(qcheck.tuple4(
    qcheck.bool(),
    observed(),
    change(web()),
    change(relay()),
  ))
  Case(
    enabled:,
    web_url:,
    relay: relay_saved,
    environment:,
    open:,
    observed:,
    web_change:,
    relay_change:,
  )
}

/// What each address is in effect, worked out from the documented order: a
/// saved value, then (for the relay) `ALBEDO_IROH_RELAY`, then the default.
/// A relay is read in its one spelling.
fn effective(
  web_url: Option(String),
  relay: Option(String),
  environment: String,
) -> pairing.Addresses {
  let from_environment = case environment {
    "" -> pairing.default_relay
    relay -> spelled(relay)
  }
  pairing.Addresses(
    option.unwrap(web_url, pairing.default_web_url),
    option.map(relay, spelled) |> option.unwrap(from_environment),
    from_environment,
  )
}

fn applied(change: Change, saved: Option(String)) -> Option(String) {
  case change {
    Keep -> saved
    Reset -> None
    Set(value) -> Some(value)
  }
}

pub fn address_changes_follow_the_tag_and_name_their_fields_test() -> Nil {
  albedo_property.run(1500, case_(), fn(c) {
    let grants =
      Grants(
        c.enabled,
        dict.from_list([
          #("id", iroh_grants.Browser("id", "phone", 1, 2)),
        ]),
        ["gone"],
        c.web_url,
        c.relay,
      )
    let invitation =
      pairing.pending(
        pairing.Invitation(
          "code",
          1,
          pairing.Endpoint("e", "https://r.example/"),
          "w",
          "",
        ),
        None,
        0,
      )
    let state =
      pairing.State(grants, case c.open {
        True -> Some(invitation)
        False -> None
      })
    // The settings form shows this as where a cleared relay field goes.
    assert pairing.default_relay_for(c.environment)
      == effective(c.web_url, None, c.environment).relay
      as string.inspect(c)
    let before = effective(c.web_url, c.relay, c.environment)
    let current = pairing.addresses_tag(before)
    let tag = case c.observed {
      Current -> current
      Older(web_url, relay) ->
        pairing.addresses_tag(effective(web_url, relay, c.environment))
      Restarted(environment) ->
        pairing.addresses_tag(effective(c.web_url, c.relay, environment))
      Text(text) -> text
    }
    // A client that read another reset target holds another tag, so it
    // cannot reset onto a relay it never saw.
    case c.observed {
      Restarted(environment) -> {
        let reviewed = effective(c.web_url, c.relay, environment)
        assert { tag == current }
          == {
            reviewed.default_relay == before.default_relay
            && reviewed.relay == before.relay
          }
          as string.inspect(c)
      }
      _ -> Nil
    }
    let outcome =
      pairing.configure(state, c.environment, tag, c.web_change, c.relay_change)
    case tag == current {
      False -> {
        assert outcome == Error(refusal.IrohAddressesChanged)
          as string.inspect(c)
      }
      True -> {
        let assert Ok(r) = outcome as string.inspect(c)
        let next =
          Grants(
            ..grants,
            web_url: applied(c.web_change, c.web_url),
            relay: applied(c.relay_change, c.relay),
          )
        let after = effective(next.web_url, next.relay, c.environment)
        let restart = c.enabled && after.relay != before.relay
        assert r.state.grants == next as string.inspect(c)
        assert r.addresses == after as string.inspect(c)
        assert r.save == { next != grants } as string.inspect(c)
        assert r.restart == restart as string.inspect(c)
        assert r.state.invitation
          == case restart {
            True -> None
            False -> state.invitation
          }
          as string.inspect(c)
        assert { pairing.addresses_tag(after) != current }
          == { after != before }
          as string.inspect(c)
        // The tag the reply carries is accepted by the next change.
        assert pairing.configure(
            r.state,
            c.environment,
            pairing.addresses_tag(r.addresses),
            Keep,
            Keep,
          )
          |> is_ok
      }
    }
  })
}

fn is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}
