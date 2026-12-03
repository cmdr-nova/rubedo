//// The daemon and the helper must agree on a saved pairing. A file the
//// helper refuses, or one with unsafe permissions or type, must not reach the
//// manager as a pairing or fall back to legacy environment variables, and
//// reading it under the home's settings lock must be reentrant.

import albedo_env
import albedo_ext_photon/config
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_file
import albedo_protect
import albedo_sdk/settings
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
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
  use write, _home <- with_home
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
}

pub fn environment_pairing_keeps_non_numeric_contacts_test() -> Nil {
  use _, _ <- with_environment([
    #("ALBEDO_PHOTON_SESSION_ID", "env-sess"),
    #("ALBEDO_PHOTON_ADDRESS", "imsg.example:443"),
    #("ALBEDO_PHOTON_RECIPIENT", "alice@example.com"),
  ])
  config.pair()
  |> should.equal(
    Some(Pair("env-sess", "imsg.example:443", "alice@example.com")),
  )
}

pub fn unsafe_modes_and_non_regular_files_reject_without_env_fallback_test() -> Nil {
  use write, home <- with_environment([
    #("ALBEDO_PHOTON_SESSION_ID", "env-sess"),
    #("ALBEDO_PHOTON_ADDRESS", "imsg.example:443"),
    #("ALBEDO_PHOTON_RECIPIENT", "alice@example.com"),
  ])
  let path = config.project_file()
  let env_pair = Pair("env-sess", "imsg.example:443", "alice@example.com")

  // Absent photon.json falls back to legacy env vars.
  config.pair() |> should.equal(Some(env_pair))

  // Permissive modes (group/world bits set) are rejected with no env fallback.
  list.each([0o644, 0o604, 0o640], fn(mode) {
    let assert Ok(Nil) =
      albedo_file.replace(
        path,
        bit_array.from_string(valid),
        sync: False,
        mode: Some(mode),
      )
    config.pair() |> should.equal(None)
    config.load() |> should.equal(None)
  })

  // Oversized 0600 file (> 65_536 bytes) is rejected with no env fallback.
  let oversized =
    "{\"projectId\":\"p\",\"projectSecret\":\""
    <> string.repeat("s", 65_536)
    <> "\",\"session\":\"sess\",\"recipient\":\"+15551234567\",\"assignedNumber\":null}"
  write(oversized)
  config.pair() |> should.equal(None)

  // Symlink pointing to a valid 0600 target is rejected with no env fallback.
  let target = albedo_file.join(home, "target.json")
  let assert Ok(Nil) =
    albedo_file.replace(
      target,
      bit_array.from_string(valid),
      sync: False,
      mode: Some(0o600),
    )
  albedo_file.delete(path)
  let assert True = make_symlink(target, path) == ok()
  config.pair() |> should.equal(None)
  albedo_file.delete(path)

  // Directory at photon.json is rejected with no env fallback.
  let assert True = make_dir(path) == ok()
  config.pair() |> should.equal(None)
  let _ = del_dir_r(path)

  // Unreadable parent (non-directory ALBEDO_HOME) is rejected with no env fallback.
  let blocker = albedo_file.join(home, "not-a-dir")
  let assert Ok(Nil) =
    albedo_file.write_private(blocker, bit_array.from_string("x"))
  let saved_home = albedo_env.lookup("ALBEDO_HOME")
  albedo_env.set("ALBEDO_HOME", blocker)
  albedo_protect.finally(
    run: fn() {
      config.pair() |> should.equal(None)
      config.load() |> should.equal(None)
    },
    after: fn() { restore("ALBEDO_HOME", saved_home) },
  )
}

pub fn settings_info_is_reentrant_under_settings_store_lock_test() -> Nil {
  use write, home <- with_home
  write(valid)
  let assert Ok(settings.Field(kind: settings.Info(read), ..)) =
    list.find(config.declaration().fields, fn(field) { field.key == "pairing" })
  let got =
    settings_store.lock(
      home,
      fn() {
        assert config.pair() == Some(expected())
        read()
      },
      fn(_) { "lock-failed" },
    )
  assert got == "+15551234567 → +15557654321 · session sess"
}

fn with_home(body: fn(fn(String) -> Nil, String) -> Nil) -> Nil {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home =
    "/tmp/albedo-photon-config-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(home) == ok()
  albedo_env.set("ALBEDO_HOME", home)
  albedo_protect.finally(
    run: fn() {
      body(
        fn(contents) {
          let assert Ok(Nil) =
            albedo_file.replace(
              config.project_file(),
              bit_array.from_string(contents),
              sync: False,
              mode: Some(0o600),
            )
          Nil
        },
        home,
      )
    },
    after: fn() {
      let _ = del_dir_r(home)
      restore("ALBEDO_HOME", previous)
    },
  )
}

fn with_environment(
  vars: List(#(String, String)),
  body: fn(fn(String) -> Nil, String) -> Nil,
) -> Nil {
  let previous = list.map(vars, fn(var) { #(var.0, albedo_env.lookup(var.0)) })
  list.each(vars, fn(var) { albedo_env.set(var.0, var.1) })
  albedo_protect.finally(run: fn() { with_home(body) }, after: fn() {
    list.each(previous, fn(var) { restore(var.0, var.1) })
  })
}

fn restore(name: String, previous: Option(String)) -> Nil {
  case previous {
    Some(value) -> albedo_env.set(name, value)
    None -> albedo_env.unset(name)
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(atom.Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
