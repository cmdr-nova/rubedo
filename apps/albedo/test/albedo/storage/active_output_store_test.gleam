//// Spill files behind active output (`storage/active_output_store`): a
//// captured spill stays readable to its session for the 15-minute lease
//// even after its owner releases it, then reads as expired and the sweep
//// removes it; a deleted session's spills and draft go at once; a spill that
//// cannot be read or created makes the capture unavailable rather than
//// wrong; and recovery survives an unreadable neighbour's metadata.
////
//// The end-to-end tests waited out or corrupted these through a daemon. The
//// store takes `now` through its `*_at` variants and runs on a temporary
//// home, so each rule is checked at its exact boundary.

import albedo/observation/active_output
import albedo/storage/active_output_store.{SegmentOrigin, Text}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/list
import gleam/option.{None}
import gleam/string

@external(erlang, "albedo_runtime_test_support", "temporary_workspace")
fn temporary_workspace() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup_workspace")
fn cleanup_workspace(path: String) -> Nil

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "list_dir")
fn list_dir(path: String) -> Result(List(Charlist), Dynamic)

@external(erlang, "os", "system_time")
fn system_time(unit: Millisecond) -> Int

type Millisecond {
  Millisecond
}

const lease = 900_000

fn spill(home: String, session: String, text: String) -> String {
  let assert Ok(id) =
    active_output_store.create(
      home,
      session,
      SegmentOrigin("run", "message", Text, 0, 0, True),
    )
  let assert Ok(Nil) = active_output_store.append(home, id, 0, text)
  id
}

fn files(home: String, extension: String) -> List(String) {
  case list_dir(home <> "/active-output") {
    Ok(names) ->
      names
      |> list.map(charlist.to_string)
      |> list.filter(string.ends_with(_, extension))
    Error(_) -> []
  }
}

pub fn a_released_lease_reads_until_it_ends_then_is_swept_test() -> Nil {
  let home = temporary_workspace()
  let now = system_time(Millisecond)
  let id = spill(home, "session", "spilled α")
  let assert Ok(Nil) = active_output_store.lease_at(home, "session", id, now)
  active_output_store.release_at(home, id, now)
  let read = fn(session, at) {
    active_output_store.read_at(home, session, id, 0, 4096, 10, at)
  }
  // A capture keeps the content readable after its owner lets go.
  assert read("session", now + lease - 1) == Ok(#("spilled α", 10, True))
  assert read("other", now) == Error(active_output_store.Expired)
  assert read("session", now + lease) == Error(active_output_store.Expired)
  active_output_store.maintenance_at(home, now + lease - 1)
  assert files(home, ".data") != []
  active_output_store.maintenance_at(home, now + lease)
  assert files(home, ".data") == []
  assert files(home, ".meta") == []
  cleanup_workspace(home)
}

pub fn a_held_spill_outlives_its_lease_until_released_test() -> Nil {
  let home = temporary_workspace()
  let now = system_time(Millisecond)
  let id = spill(home, "session", "held")
  let assert Ok(Nil) = active_output_store.lease_at(home, "session", id, now)
  // Its owner, this process, is alive: a sweep past the lease keeps it.
  active_output_store.maintenance_at(home, now + 2 * lease)
  assert files(home, ".data") != []
  // Released after its lease and its spill window, it goes at once.
  active_output_store.release_at(home, id, now + 2 * lease)
  assert files(home, ".data") == []
  cleanup_workspace(home)
}

pub fn revoking_a_session_removes_only_its_spills_and_draft_test() -> Nil {
  let home = temporary_workspace()
  let _ = spill(home, "deleted", "gone")
  let kept = spill(home, "kept", "stays")
  let projection =
    active_output.new(home, "deleted", "generation")
    |> active_output.observe("run", "m", Text, "draft text", None)
    |> active_output.flush_text
  let _ = projection
  assert active_output_store.load_draft(home, "deleted") != None
  active_output_store.revoke(home, "deleted")
  assert active_output_store.load_draft(home, "deleted") == None
  assert list.map(
      active_output_store.list_session_metas(home, "deleted"),
      fn(meta) { meta.id },
    )
    == []
  assert list.map(
      active_output_store.list_session_metas(home, "kept"),
      fn(meta) { meta.id },
    )
    == [kept]
  cleanup_workspace(home)
}

/// Over 64 KiB, so the delta spills.
fn large() -> String {
  string.repeat("spilled head ", 6000)
}

pub fn an_unreadable_spill_makes_the_capture_unavailable_test() -> Nil {
  let home = temporary_workspace()
  let projection =
    active_output.new(home, "session", "generation")
    |> active_output.observe("run", "m", Text, large(), None)
  let assert [data] = files(home, ".data")
  let path = home <> "/active-output/" <> data
  let _ = delete(path)
  let _ = make_dir(path)
  let assert Error(_) = active_output.contents(projection)
  // The next attempt starts clean.
  let projection =
    active_output.retry(projection)
    |> active_output.observe("run", "m", Text, "after", None)
  assert active_output.contents(projection) == Ok([#(Text, "after", None)])
  cleanup_workspace(home)
}

pub fn a_spill_that_cannot_be_made_is_unavailable_not_truncated_test() -> Nil {
  let home = temporary_workspace()
  // The spill directory's place is taken by a file.
  let _ = write_file(home <> "/active-output", <<"not a directory">>)
  let projection =
    active_output.new(home, "session", "generation")
    |> active_output.observe("run", "m", Text, "inline ", None)
    |> active_output.observe("run", "m", Text, large(), None)
  let assert Error(_) = active_output.capture(projection)
  // A failed attempt does not poison the next one, while it stays inline.
  let projection =
    active_output.retry(projection)
    |> active_output.observe("run", "m", Text, "small", None)
  assert active_output.contents(projection) == Ok([#(Text, "small", None)])
  cleanup_workspace(home)
}

pub fn recovery_reads_a_spilled_tail_past_an_unreadable_neighbour_test() -> Nil {
  let home = temporary_workspace()
  let tail = "appended tail α🙂"
  let _ =
    active_output.new(home, "session", "generation")
    |> active_output.observe("run", "m", Text, large(), None)
    |> active_output.observe("run", "m", Text, tail, None)
    |> active_output.flush_text
  let _ =
    write_file(home <> "/active-output/" <> string.repeat("0", 32) <> ".meta", <<
      131,
      "bad",
    >>)
  let recovered = active_output.recover(home, "session", 0)
  assert recovered.text == large() <> tail
  active_output.finish_recovery(home, "session", recovered.ids)
  assert files(home, ".data") == []
  cleanup_workspace(home)
}
