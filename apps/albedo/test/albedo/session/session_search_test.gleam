//// Session search and the children filter: text matches a working
//// directory's last segment rather than any ancestor, and `children` splits
//// roots from sessions with a parent. Both are predicates of one bounded
//// membership query.

import albedo/session/registry
import albedo/session/session_collection
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_sdk/store
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

fn filter(
  search: Option(String),
  children: Option(Bool),
) -> session_collection.Filter {
  session_collection.Filter(
    roots: False,
    parent: None,
    family: None,
    workspace: None,
    search:,
    archived: None,
    acp: None,
    worktree: None,
    pinned: None,
    children:,
    empty: None,
    frequent: False,
    include_ids: None,
    exclude_ids: [],
  )
}

fn seed(ledger: store.Store, id: String, cwd: String) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at) VALUES(?,?,'test','chat',1,1)",
      [sqlight.text(id), sqlight.text(cwd)],
    )
  Nil
}

fn listed(
  ledger: store.Store,
  search: Option(String),
  children: Option(Bool),
) -> List(String) {
  let assert Ok(ids) = session_collection.ids(ledger, filter(search, children))
  list.sort(ids, string.compare)
}

pub fn search_matches_a_working_directorys_last_segment_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  seed(
    ledger,
    "root-proto",
    "/Users/dawn/.albedo/wt/tangled-ac1e677b/ts-sdk-proto",
  )
  seed(ledger, "root-sdk", "/Users/dawn/proj/ts-sdk")
  seed(ledger, "root-other", "/Users/dawn/proj/other")

  // A basename and a prefix of one, in any case.
  assert listed(ledger, Some("ts-sdk"), None) == ["root-proto", "root-sdk"]
  assert listed(ledger, Some("TS-SDK"), None) == ["root-proto", "root-sdk"]
  assert listed(ledger, Some("sdk"), None) == ["root-proto", "root-sdk"]
  // A substring inside the last segment, not its first characters.
  assert listed(ledger, Some("proto"), None) == ["root-proto"]
  // An ancestor directory alone is not the working directory's name.
  assert listed(ledger, Some("proj"), None) == []
  assert listed(ledger, Some("tangled"), None) == []

  assert store.close(ledger) == Ok(Nil)
}

pub fn the_children_filter_splits_roots_from_their_children_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  seed(ledger, "root", "/Users/dawn/proj/ts-sdk")
  seed(ledger, "child", "/Users/dawn/.albedo/wt/tangled-ac1e677b/ts-sdk-proto")
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES('child','root','ts-sdk-dev',1,1)",
      [],
    )

  assert listed(ledger, None, None) == ["child", "root"]
  assert listed(ledger, None, Some(True)) == ["child"]
  assert listed(ledger, None, Some(False)) == ["root"]
  // The text search composes with it: the child is found by its directory.
  assert listed(ledger, Some("ts-sdk"), Some(True)) == ["child"]
  assert listed(ledger, Some("ts-sdk"), Some(False)) == ["root"]

  assert store.close(ledger) == Ok(Nil)
}
