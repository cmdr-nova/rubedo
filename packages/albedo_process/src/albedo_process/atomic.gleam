//// Lock-free 64-bit integer arrays backed by BEAM `atomics`.
////
//// Indices are 1-based and every slot starts at `0`. `new` allocates signed
//// 64-bit slots; `new_unsigned` allocates unsigned 64-bit slots.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom

/// A fixed-size array of 64-bit atomic integers, indexed from `1`.
pub type Atomic

type Option {
  Signed(Bool)
}

/// Allocates `size` signed 64-bit atomic integer slots initialized to `0`.
pub fn new(size: Int) -> Atomic {
  atomics_new(size, [])
}

/// Allocates `size` unsigned 64-bit atomic integer slots initialized to `0`.
pub fn new_unsigned(size: Int) -> Atomic {
  atomics_new(size, [Signed(False)])
}

/// Reads the current value at 1-based `index`.
@external(erlang, "atomics", "get")
pub fn get(atomic: Atomic, index: Int) -> Int

/// Writes `value` at 1-based `index`.
pub fn put(atomic: Atomic, index: Int, value: Int) -> Nil {
  let _written = atomics_put(atomic, index, value)
  Nil
}

/// Atomically adds `increment` to the slot at 1-based `index`.
pub fn add(atomic: Atomic, index: Int, increment: Int) -> Nil {
  let _added = atomics_add(atomic, index, increment)
  Nil
}

/// Atomically subtracts `decrement` from the slot at 1-based `index` and
/// returns the new value.
@external(erlang, "atomics", "sub_get")
pub fn sub_get(atomic: Atomic, index: Int, decrement: Int) -> Int

/// Atomically replaces the slot at 1-based `index` with `desired` when its
/// current value equals `expected`, returning `True` on exchange.
pub fn compare_exchange(
  atomic: Atomic,
  index: Int,
  expected: Int,
  desired: Int,
) -> Bool {
  atomics_compare_exchange(atomic, index, expected, desired)
  == atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "atomics", "new")
fn atomics_new(size: Int, options: List(Option)) -> Atomic

@external(erlang, "atomics", "put")
fn atomics_put(atomic: Atomic, index: Int, value: Int) -> Dynamic

@external(erlang, "atomics", "add")
fn atomics_add(atomic: Atomic, index: Int, increment: Int) -> Dynamic

@external(erlang, "atomics", "compare_exchange")
fn atomics_compare_exchange(
  atomic: Atomic,
  index: Int,
  expected: Int,
  desired: Int,
) -> Dynamic
