//// Values kept for the daemon's lifetime under a key, each until it expires.
////
//// Contract:
////
//// - `new(namespace, decoder)` uses the decoder on every read. A mismatched
////   value is a miss. Define each stable namespace in its owning module.
//// - `put_until` keeps a value until an absolute system time in
////   milliseconds, for expiry times that come from a server or a clock
////   reading. `put_for` keeps a value for an elapsed duration measured on the
////   monotonic clock, so a change to the wall clock does not shorten or
////   extend it.
//// - `get` returns the value only while the current time is before its
////   deadline. The owner sweeps expired entries every second and before writes.
////   Each namespace holds at most 1024 entries, evicting the oldest write.
//// - Entries outlive the process that stored them and are lost when the
////   daemon stops. Nothing is written to disk.
//// - Times are read unscaled from the VM: a test clock scale does not change
////   when an entry expires.
////
//// A put replaces the previous entry for the key. Concurrent puts to one key
//// leave one of the values; there is no read-modify-write operation.

import albedo/clock
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/result

/// A namespace of expiring values of one type.
pub opaque type Memo(value) {
  Memo(namespace: String, decoder: decode.Decoder(value))
}

type Deadline {
  SystemBefore(ms: Int)
  MonotonicBefore(ms: Int)
}

/// The handle for `namespace`. See the module contract on owning a namespace.
pub fn new(namespace: String, decoder: decode.Decoder(value)) -> Memo(value) {
  Memo(namespace, decoder)
}

/// Keeps `value` under `key` until the system time reaches `system_ms`.
pub fn put_until(
  memo: Memo(value),
  key: String,
  value: value,
  until system_ms: Int,
) -> Nil {
  native_put(memo.namespace, key, #(value, SystemBefore(system_ms)))
}

/// Keeps `value` under `key` for `elapsed_ms` of monotonic time from now.
pub fn put_for(
  memo: Memo(value),
  key: String,
  value: value,
  for elapsed_ms: Int,
) -> Nil {
  native_put(memo.namespace, key, #(
    value,
    MonotonicBefore(clock.monotonic_ms() + elapsed_ms),
  ))
}

/// The value under `key`, unless it is absent or expired.
pub fn get(memo: Memo(value), key: String) -> Result(value, Nil) {
  case native_get(memo.namespace, key) {
    Ok(#(value, deadline)) ->
      case live(deadline) {
        True -> decode.run(value, memo.decoder) |> result.replace_error(Nil)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// Drops the entry under `key`, expired or not.
pub fn remove(memo: Memo(value), key: String) -> Nil {
  native_remove(memo.namespace, key)
}

fn live(deadline: Deadline) -> Bool {
  case deadline {
    SystemBefore(ms) -> clock.system_ms() < ms
    MonotonicBefore(ms) -> clock.monotonic_ms() < ms
  }
}

@external(erlang, "albedo_sdk_memo", "put")
fn native_put(namespace: String, key: String, entry: #(value, Deadline)) -> Nil

@external(erlang, "albedo_sdk_memo", "get")
fn native_get(
  namespace: String,
  key: String,
) -> Result(#(Dynamic, Deadline), Nil)

@external(erlang, "albedo_sdk_memo", "remove")
fn native_remove(namespace: String, key: String) -> Nil
