//// Process helpers: naming a process for observation, naming a callback
//// without its environment, and collecting a process's garbage once what it
//// holds grows.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process
import gleam/list
import gleam/result

/// Names the calling process for observation, as `{Kind, Id}`, the label
/// `proc_lib` reports and an operator's inspection can find it by.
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

/// Collects the calling process's garbage once its heap and the off-heap
/// binaries it references pass `words` together. A process that hands large
/// binaries on keeps a small heap, and an idle one never collects by itself:
/// without this it pins the last ones it handled.
pub fn collect_over(words: Int) -> Nil {
  case held_words() > words {
    True -> {
      garbage_collect()
      Nil
    }
    False -> Nil
  }
}

/// Decodes an Erlang `pid()` from a dynamic term.
pub fn decode_pid(value: Dynamic) -> Result(process.Pid, Nil) {
  case is_pid(value) {
    True -> Ok(unsafe_pid(value))
    False -> Error(Nil)
  }
}

/// A `gleam/dynamic/decode` decoder for Erlang process identifiers.
pub fn pid_decoder() -> decode.Decoder(process.Pid) {
  decode.new_primitive_decoder("Pid", fn(value) {
    case decode_pid(value) {
      Ok(pid) -> Ok(pid)
      Error(Nil) -> Error(process.self())
    }
  })
}

/// The calling process's heap plus the binaries it references, in words, as
/// the collector last counted them.
fn held_words() -> Int {
  let sizes = {
    use name <- decode.field(0, atom.decoder())
    use words <- decode.field(1, decode.int)
    decode.success(#(atom.to_string(name), words))
  }
  process_info(self(), atom.create("garbage_collection_info"))
  |> decode.run(decode.at([1], decode.list(sizes)))
  |> result.unwrap([])
  |> list.filter(fn(size) {
    list.contains(
      [
        "heap_block_size",
        "old_heap_block_size",
        "mbuf_size",
        "bin_vheap_size",
        "bin_old_vheap_size",
      ],
      size.0,
    )
  })
  |> list.fold(0, fn(total, size) { total + size.1 })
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

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_pid(value: Dynamic) -> process.Pid
