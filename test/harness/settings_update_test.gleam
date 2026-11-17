//// Callback and encoder rejection are SDK boundaries no HTTP route exposes.
//// A disposable VM isolates ALBEDO_HOME while exercising the real store/lock.

import albedo/daemon/core_store
import albedo/harness/extension/selection
import albedo/harness/extensions/rolling/extension as rolling_extension
import albedo/harness/extensions/snapcompact/extension as snapcompact
import albedo/harness/sdk/settings
import albedo/harness/sdk/store
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleeunit/should

pub fn rejected_updates_leave_saved_bytes_untouched_test() -> Nil {
  assert fixtures()
}

fn section() -> settings.Section(Int) {
  let count = settings.whole("count", "Count", "Fixture count", 0, 0, 10)
  let decoder = {
    use count <- settings.value(count)
    decode.success(count)
  }
  settings.section(
    "update-fixture",
    "Update fixture",
    settings.Tools,
    [settings.field(count)],
    decoder,
    fn(count) {
      case count <= 5 {
        True -> Ok(count)
        False -> Error("fixture cross-field constraint")
      }
    },
  )
}

fn encode(count: Int) -> List(settings.Edit) {
  [settings.Set("count", json.int(count))]
}

pub fn verify() -> Nil {
  let section = section()
  // Missing sections must feed their defaults to the callback.
  write("{\"unrelated\":{\"keep\":true}}")
  settings.update(section, encode, fn(count) { Ok(count + 1) })
  |> should.equal(Ok(1))
  settings.load_section(section) |> should.equal(Ok(1))
  let before = read()

  settings.update(
    section,
    fn(_) { panic as "rejected callback was encoded" },
    fn(_) { Error("refused") },
  )
  |> should.equal(Error("refused"))
  read() |> should.equal(before)

  // A valid typed value can still violate declared field or section rules.
  settings.update(section, encode, fn(_) { Ok(11) }) |> should.be_error
  read() |> should.equal(before)
  settings.update(section, encode, fn(_) { Ok(7) }) |> should.be_error
  read() |> should.equal(before)
  settings.update(
    section,
    fn(_) { [settings.Set("count", json.string("wrong type"))] },
    Ok,
  )
  |> should.be_error
  read() |> should.equal(before)

  write(
    "{\"unrelated\":{\"keep\":true},\"update-fixture\":{\"count\":2,\"keep\":true}}",
  )
  settings.update(section, fn(_) { [settings.Remove("count")] }, Ok)
  |> should.equal(Ok(0))
  json.parse(read(), decode.at(["update-fixture", "keep"], decode.bool))
  |> should.equal(Ok(True))
  json.parse(read(), decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))
  let deleted = read()
  settings.update(section, fn(_) { [settings.Remove("count")] }, Ok)
  |> should.equal(Ok(0))
  read() |> should.equal(deleted)
  settings.update(
    section,
    fn(_) { [settings.Remove("keep"), settings.Set("count", json.int(11))] },
    Ok,
  )
  |> should.be_error
  read() |> should.equal(deleted)
  settings.update(
    section,
    fn(_) { [settings.Remove("count"), settings.Set("count", json.int(1))] },
    Ok,
  )
  |> should.be_error
  read() |> should.equal(deleted)

  write("{\"raisedCaps\":{\"other\":true},\"unrelated\":{\"keep\":true}}")
  selection.raise_cap("model", True) |> should.equal(Ok(Nil))
  selection.raised_caps() |> list.contains("model") |> should.be_true
  selection.raise_cap("model", False) |> should.equal(Ok(Nil))
  json.parse(
    read(),
    decode.at(["raisedCaps"], decode.dict(decode.string, decode.bool)),
  )
  |> should.equal(Ok(dict.from_list([#("other", True)])))
  json.parse(read(), decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))

  verify_global_choices()

  write("{}")
  concurrent(fn(change) { settings.update(section, encode, change) })
  settings.load_section(section) |> should.equal(Ok(2))

  // Malformed existing data must never be repaired by invoking the callback.
  [
    "{",
    "[]",
    "{\"update-fixture\":[]}",
    "{\"update-fixture\":{\"count\":\"wrong type\"}}",
    "{\"update-fixture\":{\"count\":7}}",
  ]
  |> each_invalid(section)
}

// HTTP settings writes have a different owner and never construct SetGlobal.
fn verify_global_choices() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  write("{\"enabled\":{\"other\":true},\"unrelated\":{\"keep\":true}}")
  selection.record(ledger, "unused", selection.SetGlobal("skills", True))
  |> should.equal(Ok(Nil))
  selection.record(ledger, "unused", selection.SetGlobal("skills", False))
  |> should.equal(Ok(Nil))
  json.parse(
    read(),
    decode.at(["enabled"], decode.dict(decode.string, decode.bool)),
  )
  |> should.equal(Ok(dict.from_list([#("other", True), #("skills", False)])))

  let installed = [rolling_extension.extension(), snapcompact.extension()]
  selection.record_selected(
    ledger,
    "unused",
    selection.SetGlobal("rolling", True),
    [],
    [],
    installed,
  )
  |> should.equal(Ok(Nil))
  selection.record_selected(
    ledger,
    "unused",
    selection.SetGlobal("snapcompact", True),
    [],
    [],
    installed,
  )
  |> should.equal(Ok(Nil))
  json.parse(
    read(),
    decode.at(["enabled"], decode.dict(decode.string, decode.bool)),
  )
  |> should.equal(
    Ok(
      dict.from_list([
        #("other", True),
        #("skills", False),
        #("rolling", False),
        #("snapcompact", True),
      ]),
    ),
  )
  json.parse(read(), decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))
  store.close(ledger)
}

fn each_invalid(
  documents: List(String),
  section: settings.Section(Int),
) -> Nil {
  case documents {
    [] -> Nil
    [document, ..rest] -> {
      write(document)
      let called = process.new_subject()
      settings.update(section, encode, fn(_) {
        process.send(called, Nil)
        Ok(1)
      })
      |> should.be_error
      process.receive(called, 0) |> should.be_error
      read() |> should.equal(document)
      each_invalid(rest, section)
    }
  }
}

@external(erlang, "albedo_settings_update_test_support", "fixtures")
fn fixtures() -> Bool

@external(erlang, "albedo_settings_update_test_support", "write")
fn write(document: String) -> Nil

@external(erlang, "albedo_settings_update_test_support", "read")
fn read() -> String

@external(erlang, "albedo_settings_update_test_support", "concurrent")
fn concurrent(
  update: fn(fn(Int) -> Result(Int, String)) -> Result(Int, String),
) -> Nil
