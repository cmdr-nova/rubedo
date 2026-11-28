//// The registry answers its callers. A subject the caller owned would hand
//// every call to the caller's own mailbox instead, so no call would be
//// answered and the daemon would log each message as unexpected.

import albedo_ext_browser/registry
import gleam/list
import gleam/option.{Some}
import gleeunit/should

fn record(id: String, at: Int) -> registry.Record {
  registry.Record(
    id:,
    endpoint: "ws://127.0.0.1:9222/devtools/browser/" <> id,
    owned: True,
    headless: Some(True),
    registered_at: at,
  )
}

pub fn keep_list_and_forget_test() -> Nil {
  let assert Ok(table) = registry.start()
  table_register(table, "session", record("a", 1))
  table_register(table, "session", record("b", 2))
  // Newest first.
  should.equal(table |> registry.browsers("session"), [
    registry.Public("b", True, 2),
    registry.Public("a", True, 1),
  ])
  should.equal(
    table |> registry.endpoint("session", "a"),
    Ok("ws://127.0.0.1:9222/devtools/browser/a"),
  )
  registry.unregister(table, "session", "a")
  should.equal(table |> registry.endpoint("session", "a"), Error(Nil))
  should.equal(table |> registry.browsers("session"), [
    registry.Public("b", True, 2),
  ])
  // Another session sees nothing of this one.
  should.equal(table |> registry.browsers("other"), [])
  // Only a session holding a browser is listed, and it leaves the list with
  // its last browser.
  should.equal(table |> registry.sessions, ["session"])
  registry.unregister(table, "session", "b")
  should.equal(table |> registry.sessions, [])
}

pub fn a_full_session_refuses_and_an_old_id_is_replaced_test() -> Nil {
  let assert Ok(table) = registry.start()
  ["a", "b", "c", "d", "e", "f", "g", "h"]
  |> list.each(fn(id) { table_register(table, "s", record(id, 1)) })
  should.equal(
    table |> registry.register("s", record("i", 9)),
    Error(registry.Full),
  )
  // Registering an id the session already holds replaces it, so a kernel that
  // registers again after a reload is not refused.
  table_register(table, "s", record("a", 5))
  should.equal(table |> registry.browsers("s") |> list.length, 8)
}

fn table_register(
  table: registry.Registry,
  session: String,
  record: registry.Record,
) -> Nil {
  table |> registry.register(session, record) |> should.equal(Ok(Nil))
}
