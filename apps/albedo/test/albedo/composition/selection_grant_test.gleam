//// A grant identifies one uninterrupted explicit opt-in. Once revoked, no
//// later selection may revive the capability held by a queued delivery.

import albedo/generated/sql/composition/selection_sql
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/selection
import albedo_sdk/storage
import albedo_sdk/store
import gleam/list
import gleam/option.{None, Some}
import qcheck

pub fn revoked_grants_stay_revoked_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use changes <- albedo_property.run(
    16,
    qcheck.fixed_length_list_from(qcheck.bounded_int(0, 2), 15),
  )
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON;",
      core_store.tables(),
    )
  let scope = storage.new(db, "honcho", [])
  let assert Ok(Nil) =
    storage.writing(scope, extension_sql.create_session_extensions)
  let _ =
    list.fold(changes, #(None, []), fn(state, change) {
      let #(previous, revoked) = state
      let assert Ok(current) =
        storage.writing(scope, fn(conn) {
          let assert Ok(Nil) = case change {
            2 -> selection_sql.record(conn, "session", "honcho")
            value ->
              selection_sql.set_extension_enabled(
                conn,
                "session",
                "honcho",
                value,
              )
          }
          selection.acquire_grant_in(scope, conn, "session")
        })
      case change, current {
        1, Some(grant) -> {
          assert case previous {
            Some(old) -> grant == old
            None -> !list.contains(revoked, grant)
          }
          #(current, revoked)
        }
        0, None | 2, None -> #(
          None,
          list.append(option.values([previous]), revoked),
        )
        _, _ -> panic as "grant disagrees with explicit selection"
      }
    })
  store.close(db)
}
