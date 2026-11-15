//// Opt-in admission measurements; disabled runtimes retain no samples.
////
//// Measurements run in the runtime process itself, so no tracing copies
//// runtime state into another mailbox. Only compact timestamps survive each
//// sample, kept in the runtime process's dictionary. Each event is one JSON
//// line appended to the file `ALBEDO_ADMISSION_MEASURE` names.

import albedo/clock
import albedo/harness/runtime/admission
import albedo/harness/runtime/state as runtime_state
import albedo/harness/sdk/getenv
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// One sample of the runtime's queues, reservations, and process size.
pub fn sample(state: runtime_state.State) -> Nil {
  case path() {
    None -> Nil
    Some(path) -> {
      let now = clock.monotonic_us()
      let previous = times()
      let pending =
        list.fold(state.waiting, dict.new(), fn(pending, request) {
          let key = key(request)
          dict.insert(
            pending,
            key,
            dict.get(previous, key) |> result.unwrap(now),
          )
        })
      let _ = put(Queued, Some(pending))
      let #(_, mailbox) = process_info(process.self(), MessageQueueLen)
      let #(_, memory) = process_info(process.self(), Memory)
      let lengths = fn(values: List(List(a))) {
        list.fold(values, 0, fn(sum, items) { sum + list.length(items) })
      }
      emit(path, [
        #("event", json.string("sample")),
        #("time_us", json.int(now)),
        #("queued", json.int(list.length(state.waiting))),
        #("deferred", json.int(lengths(dict.values(state.deferred)))),
        #("command_waiters", json.int(lengths(dict.values(state.commands)))),
        #(
          "open_waiters",
          json.int(
            lengths(
              list.map(dict.values(state.booting), fn(booting) {
                booting.waiters
              }),
            ),
          ),
        ),
        #("active", json.int(dict.size(state.working))),
        #("mailbox", json.int(mailbox)),
        #(
          "oldest_us",
          json.int(
            list.fold(dict.values(pending), 0, fn(oldest, since) {
              int.max(oldest, now - since)
            }),
          ),
        ),
        #("process_bytes", json.int(memory)),
        #("queued_bytes", json.int(external_size(state.waiting))),
        #(
          "max_request_bytes",
          json.int(
            list.fold(state.waiting, 0, fn(largest, request) {
              int.max(largest, external_size(request))
            }),
          ),
        ),
        #("reservations", reservations(state.admission)),
      ])
    }
  }
}

/// A worker started on `request`: how long it waited in the queue.
pub fn started(ticket: Reference, request: runtime_state.BootRequest) -> Nil {
  case path() {
    None -> Nil
    Some(path) -> {
      let now = clock.monotonic_us()
      let class = class(request)
      let wait = now - { dict.get(times(), key(request)) |> result.unwrap(now) }
      let _ = put(Started(ticket), Some(#(now, class, wait)))
      emit(path, [
        #("event", json.string("started")),
        #("ticket", json.string(ticket_id(ticket))),
        #("class", json.string(class)),
        #("time_us", json.int(now)),
        #("wait_us", json.int(wait)),
      ])
    }
  }
}

/// A started worker finished with `outcome`: how long it ran.
pub fn finished(ticket: Reference, outcome: String) -> Nil {
  case erase(Started(ticket)), path() {
    Some(#(since, class, wait)), Some(path) -> {
      let now = clock.monotonic_us()
      emit(path, [
        #("event", json.string("finished")),
        #("ticket", json.string(ticket_id(ticket))),
        #("class", json.string(class)),
        #("outcome", json.string(outcome)),
        #("time_us", json.int(now)),
        #("service_us", json.int(now - since)),
        #("queue_and_service_us", json.int(wait + now - since)),
      ])
    }
    _, _ -> Nil
  }
}

/// Queue identity keeps only references and compact reply addresses.
type Key {
  Generation(kind: String, generation: Reference)
  Observation(reply: runtime_state.ObservationReply, retries: Int)
  Spare(ticket: Reference)
  SpareStop(ticket: Reference)
}

fn key(request: runtime_state.BootRequest) -> Key {
  case request {
    runtime_state.WarmSpare(ticket) -> Spare(ticket)
    runtime_state.StopSpare(ticket, _) -> SpareStop(ticket)
    runtime_state.Observe(reply:, retries:, ..) -> Observation(reply, retries)
    runtime_state.StopKernel(generation:, ..) ->
      Generation("stop_kernel", generation)
    runtime_state.Compose(generation:, ..) -> Generation("compose", generation)
    runtime_state.BootKernel(generation:, ..) ->
      Generation("boot_kernel", generation)
    runtime_state.AttachKernel(generation:, ..) ->
      Generation("attach_kernel", generation)
    runtime_state.UpgradeKernel(generation:, ..) ->
      Generation("upgrade_kernel", generation)
    runtime_state.RecomposeDesired(generation:, ..) ->
      Generation("recompose_desired", generation)
    runtime_state.SwapStale(generation:, ..) ->
      Generation("swap_stale", generation)
    runtime_state.ApplyReload(generation:, ..) ->
      Generation("apply_reload", generation)
  }
}

fn class(request: runtime_state.BootRequest) -> String {
  case request {
    runtime_state.StopKernel(..) -> "stop"
    runtime_state.Observe(..) -> "observation"
    runtime_state.WarmSpare(..) -> "warmup"
    runtime_state.StopSpare(..) -> "spare_stop"
    _ -> "preparation"
  }
}

/// The admission pool's counters, as the native owner reports them.
fn reservations(pool: admission.Pool) -> Json {
  decode.run(admission_stats(pool), decode.dict(atom.decoder(), decode.int))
  |> result.unwrap(dict.new())
  |> dict.to_list
  |> list.map(fn(entry) { #(atom.to_string(entry.0), json.int(entry.1)) })
  |> json.object
}

fn emit(path: String, event: List(#(String, Json))) -> Nil {
  let _ =
    append_file(path, <<json.to_string(json.object(event)):utf8, "\n">>, [
      Append,
    ])
  Nil
}

fn ticket_id(ticket: Reference) -> String {
  charlist.to_string(ref_to_list(ticket))
}

/// The measurement file, read once per runtime process.
fn path() -> Option(String) {
  case get(MeasurePath) {
    Some(path) -> path
    None -> {
      let path = getenv.lookup("ALBEDO_ADMISSION_MEASURE")
      let _ = put(MeasurePath, Some(path))
      path
    }
  }
}

fn times() -> Dict(Key, Int) {
  get(Queued) |> option.unwrap(dict.new())
}

/// Process dictionary keys. Each has one value type, read through `get`.
type Slot {
  MeasurePath
  Queued
  Started(ticket: Reference)
}

fn get(slot: Slot) -> Option(a) {
  let value = dictionary_get(slot)
  case value == atom.to_dynamic(atom.create("undefined")) {
    True -> None
    False -> coerce(value)
  }
}

fn erase(slot: Slot) -> Option(a) {
  let value = dictionary_erase(slot)
  case value == atom.to_dynamic(atom.create("undefined")) {
    True -> None
    False -> coerce(value)
  }
}

type InfoItem {
  MessageQueueLen
  Memory
}

type WriteMode {
  Append
}

@external(erlang, "erlang", "get")
fn dictionary_get(slot: Slot) -> Dynamic

@external(erlang, "erlang", "erase")
fn dictionary_erase(slot: Slot) -> Dynamic

/// Values are stored wrapped in `Some`, so an unset slot reads `undefined`.
@external(erlang, "erlang", "put")
fn put(slot: Slot, value: Option(a)) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: Dynamic) -> a

@external(erlang, "erlang", "process_info")
fn process_info(pid: process.Pid, item: InfoItem) -> #(InfoItem, Int)

@external(erlang, "erlang", "external_size")
fn external_size(value: a) -> Int

@external(erlang, "erlang", "ref_to_list")
fn ref_to_list(reference: Reference) -> Charlist

@external(erlang, "file", "write_file")
fn append_file(path: String, bytes: BitArray, modes: List(WriteMode)) -> Dynamic

@external(erlang, "albedo_runtime_admission", "stats")
fn admission_stats(pool: admission.Pool) -> Dynamic

/// Worker completion describes its result, rather than merely its arrival.
pub fn outcome(message: runtime_state.Message) -> String {
  case message {
    runtime_state.Stopped(_, _, Ok(_))
    | runtime_state.SpareStopped(_, _, Ok(_)) -> "confirmed_stop"
    runtime_state.Stopped(_, _, Error(_))
    | runtime_state.SpareStopped(_, _, Error(_)) -> "failed_stop"
    runtime_state.Composed(_, _, Error(_))
    | runtime_state.Booted(_, _, Error(_))
    | runtime_state.Recomposed(_, _, _, Error(_), _)
    | runtime_state.UpgradedKernel(_, _, _, Error(_), _)
    | runtime_state.Reattached(_, _, _, Error(_), _)
    | runtime_state.SpareReady(_, Error(_))
    | runtime_state.Observed(_, _, _, _, Error(_), _, _) -> "error"
    runtime_state.Observed(
      _,
      _,
      _,
      _,
      _,
      _,
      runtime_state.CompositionResult(Error(_)),
    )
    | runtime_state.Observed(
        _,
        _,
        _,
        _,
        _,
        _,
        runtime_state.CatalogResult(Error(_)),
      ) -> "error"
    runtime_state.ReloadFinished(_, _, _, runtime_state.ReloadRejected(_)) ->
      "error"
    runtime_state.ReloadFinished(_, _, _, runtime_state.ReloadUncertain(_)) ->
      "uncertain"
    _ -> "success"
  }
}
