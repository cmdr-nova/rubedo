//// Process helpers shared by the daemon, the harness and the SDK: naming a
//// process for observation, naming a callback without its environment, and
//// collecting a process's garbage once its heap grows.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}

/// Names the calling process for observation, as `{Kind, Id}`. Inspection
/// and the operator's reports find albedo processes by this label.
pub fn label(kind: String, id: id) -> Nil {
  set_label(#(atom.create(kind), id))
  Nil
}

/// `module:name` of a callback. Only its function metadata is read: a
/// closure's environment is never printed, since it may hold secrets.
pub fn callback_name(callback: callback) -> String {
  let module = fun_info(callback, atom.create("module"))
  let name = fun_info(callback, atom.create("name"))
  atom.to_string(module.1) <> ":" <> atom.to_string(name.1)
}

/// Collects the calling process's garbage once its heap passes `words`.
pub fn collect_over(words: Int) -> Nil {
  let heap = process_info(self(), atom.create("total_heap_size"))
  case decode.run(heap, decode.at([1], decode.int)) {
    Ok(size) if size > words -> {
      garbage_collect()
      Nil
    }
    _ -> Nil
  }
}

@external(erlang, "proc_lib", "set_label")
fn set_label(label: #(Atom, id)) -> Atom

@external(erlang, "erlang", "fun_info")
fn fun_info(callback: callback, item: Atom) -> #(Atom, Atom)

@external(erlang, "erlang", "self")
fn self() -> Dynamic

@external(erlang, "erlang", "process_info")
fn process_info(pid: Dynamic, item: Atom) -> Dynamic

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool
