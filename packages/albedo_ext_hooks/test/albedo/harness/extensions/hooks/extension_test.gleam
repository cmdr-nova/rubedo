//// Whether hooks.json configures a command for an event decides whether a
//// turn step starts a Python helper at all. The E2E suite only writes
//// well-formed files, so the malformed shapes (a file that does not parse, an
//// event that holds something other than a list, a `hooks` member that is
//// not an object) are pinned here.

import albedo/harness/extensions/hooks/extension as hooks
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list

pub fn configured_cases_test() -> Nil {
  let directory = temporary_workspace()
  let cases = [
    #("not json", True),
    #("", True),
    #("{\"hooks\":{\"Stop\":[{\"hooks\":[]}]}}", True),
    #("{\"hooks\":{\"Stop\":[]}}", False),
    #("{\"hooks\":{}}", False),
    #("{\"hooks\":{\"Stop\":\"sh x\"}}", False),
    #("{\"hooks\":{\"Stop\":{\"a\":1}}}", False),
    #("{\"hooks\":{\"Stop\":null}}", False),
    #("{\"hooks\":[]}", True),
    #("{}", True),
    #("[]", True),
    #("{\"hooks\":{\"PreToolUse\":[{}]}}", False),
    #("{\"hooks\":{\"Stop\":[1]}} trailing", True),
    #("{\"other\":1,\"hooks\":{\"Stop\":[0]}}", True),
  ]
  let answers =
    list.map(cases, fn(item) {
      let path = directory <> "/hooks.json"
      write_file(path, item.0)
      #(item.0, hooks.configured(path, "Stop"))
    })
  let missing = hooks.configured(directory <> "/missing.json", "Stop")
  let unreadable = hooks.configured(directory, "Stop")
  cleanup_workspace(directory)
  assert answers == cases
  assert missing == False
  assert unreadable == False
}

fn temporary_workspace() -> String {
  let directory = "/tmp/albedo-hooks-" <> int.to_string(unique())
  let _ = ensure_dir(directory <> "/")
  directory
}

fn cleanup_workspace(path: String) -> Nil {
  let _ = del_dir_r(path)
  Nil
}

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

/// Answers `ok`, which Gleam has no type for.
@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic
