//// The daemon and the helper must agree on a saved pairing. A file the
//// helper refuses must not reach the manager as a pairing, or every tick
//// starts a helper that exits before it can connect.

import albedo_env
import albedo_ext_photon/config
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_file
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleeunit/should

const valid =
  "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":\"+15557654321\"}"

fn without_assigned_number() -> String {
  "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":null}"
}

fn expected() -> Pair {
  Pair("sess", "spectrum:p", "+15551234567")
}

pub fn saved_pairing_matches_the_helper_test() -> Nil {
  with_home(fn(write) {
    write(valid)
    config.pair() |> should.equal(Some(expected()))

    // The helper accepts a null assigned number and writes it before the line
    // is assigned.
    write(without_assigned_number())
    config.pair() |> should.equal(Some(expected()))

    // The helper requires the phone and every optional field as it would read
    // them, so accepting a subset here would start a helper that cannot run.
    [
      #(
        "email contact",
        "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"alice@example.com\",\"assignedNumber\":null}",
      ),
      #(
        "short number",
        "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+1555123\",\"assignedNumber\":null}",
      ),
      #(
        "zero-leading number",
        "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+05551234567\",\"assignedNumber\":null}",
      ),
      #(
        "missing secret",
        "{\"projectId\":\"p\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":null}",
      ),
      #(
        "empty secret",
        "{\"projectId\":\"p\",\"projectSecret\":\"\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":null}",
      ),
      #(
        "missing assigned number",
        "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+15551234567\"}",
      ),
      #(
        "invalid assigned number",
        "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":\"line\"}",
      ),
      #(
        "empty session",
        "{\"projectId\":\"p\",\"projectSecret\":\"s\",\"session\":\"\",\"recipient\":\"+15551234567\",\"assignedNumber\":null}",
      ),
      #(
        "empty project",
        "{\"projectId\":\"\",\"projectSecret\":\"s\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":null}",
      ),
      #("malformed", "{"),
    ]
    |> list.each(fn(entry) {
      write(entry.1)
      config.pair() |> should.equal(None)
    })
  })
}

pub fn environment_pairing_keeps_non_numeric_contacts_test() -> Nil {
  with_environment(
    [
      #("ALBEDO_PHOTON_SESSION_ID", "sess"),
      #("ALBEDO_PHOTON_ADDRESS", "imsg.example:443"),
      #("ALBEDO_PHOTON_RECIPIENT", "alice@example.com"),
    ],
    fn() {
      config.pair()
      |> should.equal(
        Some(Pair("sess", "imsg.example:443", "alice@example.com")),
      )
    },
  )
}

fn with_home(body: fn(fn(String) -> Nil) -> Nil) -> Nil {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home = "/tmp/albedo-photon-config-" <> int.to_string(unique())
  albedo_env.set("ALBEDO_HOME", home)
  body(fn(contents) {
    let assert Ok(Nil) =
      albedo_file.replace(
        config.project_file(),
        bit_array.from_string(contents),
        sync: False,
        mode: None,
      )
    Nil
  })
  let _ = delete(config.project_file())
  let _ = del_dir(home)
  restore("ALBEDO_HOME", previous)
}

fn with_environment(vars: List(#(String, String)), body: fn() -> Nil) -> Nil {
  let previous = list.map(vars, fn(var) { #(var.0, albedo_env.lookup(var.0)) })
  list.each(vars, fn(var) { albedo_env.set(var.0, var.1) })
  with_home(fn(_) { body() })
  list.each(previous, fn(var) { restore(var.0, var.1) })
}

fn restore(name: String, previous: Option(String)) -> Nil {
  case previous {
    Some(value) -> albedo_env.set(name, value)
    None -> albedo_env.unset(name)
  }
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(path: String) -> Dynamic
