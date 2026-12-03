//// Trace patterns are VM-wide. A test that turns a pattern off also turns it
//// off for any other test tracing the same function, so a measurement that
//// sets patterns runs under this lock while other modules run in parallel.

import gleam/erlang/atom
import gleam/erlang/process

/// Runs `measure` while no other measurement holding this lock runs.
pub fn exclusive(measure: fn() -> a) -> a {
  global_trans(
    #(atom.create("albedo_test_trace_patterns"), process.self()),
    measure,
    [node()],
  )
}

@external(erlang, "global", "trans")
fn global_trans(
  id: #(atom.Atom, process.Pid),
  run: fn() -> a,
  nodes: List(atom.Atom),
) -> a

@external(erlang, "erlang", "node")
fn node() -> atom.Atom
