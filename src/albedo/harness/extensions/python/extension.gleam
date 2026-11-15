//// The single model-facing tool. Host capabilities are ordinary Python functions.

import albedo/harness/extensions/python/place
import albedo/harness/extensions/python/rpc as cells
import albedo/harness/extensions/python/transfer
import albedo/harness/kernel as python
import albedo/harness/kernel/journal
import albedo/harness/kernel/tool as cell_tool
import albedo/harness/sdk/capability
import albedo/harness/sdk/client_api
import albedo/harness/sdk/command
import albedo/harness/sdk/extension
import albedo/harness/sdk/history as conversation
import albedo/harness/sdk/host
import albedo/harness/sdk/storage
import albedo/openai_api/replay
import albedo/openai_api/types
import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const default_timeout_ms = 300_000

fn definition() -> types.Tool {
  types.Tool(
    cell_tool.name,
    "Execute Python in your persistent session. Provide code (string); timeout_ms (integer, 1–3600000) is optional and defaults to 300000. Cells still running after 60 seconds return status=backgrounded and keep running under their cell id, with the original timeout_ms deadline. The session wakes automatically when they finish, so you can end your turn instead of polling or sleeping. Do other useful work without changing variables the running cell uses, or give the user a short status report and end your turn. await cells.cancel(id) cancels a running cell and suppresses its wake; jobs the cell started keep running, and the cancel names them. Read finished results with output.read(id) and await cells.info(id); reading output, source, status, or trace after completion suppresses its wake. Top-level await works. Variables stay alive. asyncio, base64, collections, datetime, functools, hashlib, itertools, json, math, os, pathlib.Path, re, shutil, sys, textwrap and time are already imported, and `from albedo import files` reaches any injected helper. A time.sleep of a second or more raises an error so it does not block the whole kernel: start the work with run() and do other useful work while it runs, and if nothing else is left, give the user a status report first, then wait with await asyncio.sleep(n). Injected tool names (files, run, cells, output, etc.) are reserved in cell globals; choose another variable name. A result is one JSON line, then the printed output as is: status and duration (the cell's wall seconds), value for a final expression, cell_id and repair when a cell fails, and truncated when the output passed the 32 KiB preview: the whole output (up to 16 MiB) is then in the file the result names, under $ALBEDO_HOME/output, kept 14 days, and output.read(cell_id, offset=32768, limit=65536) pages the retained output, including its spill file up to 16 MiB, while the cell is among the 16 most recent; offsets are bytes, and reads crossing discarded output raise. The kernel's memory is capped at 256 MiB: a cell that pushes it past the cap is interrupted and told so, the namespace stays, so del what you no longer need or work in smaller pieces. Failed cells are retained: await cells.read(id) for bounded source, await cells.info(id) for its status (ok, error, interrupted, started, saved) without source, await cells.trace(id) for what the cell read, ran and changed. await output.read_shell(command_id, offset=0, limit=4000) reads retained output from a human's ! shell command in this session without executing anything. It returns {text, next_offset}; follow next_offset until null. Offsets are sanitized UTF-8 bytes; limit is 4–65536, pages never split a codepoint, and capture retains at most 16 MiB. This differs from output.read for kernel cells/jobs.",
    json.object([
      #("type", json.string("object")),
      #("additionalProperties", json.bool(False)),
      #("required", json.array(["code"], json.string)),
      #(
        "properties",
        json.object([
          #("code", json.object([#("type", json.string("string"))])),
          #(
            "timeout_ms",
            json.object([
              #("type", json.string("integer")),
              #("minimum", json.int(1)),
              #("maximum", json.int(3_600_000)),
            ]),
          ),
        ]),
      ),
    ]),
    // Strict schemas list every property as required, which `timeout_ms` is not.
    False,
  )
}

/// A model can inspect only its session's user-command capture, never launch one.
fn read_shell_output(
  context: host.Context,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "user_shell_output.read" -> {
      let decoder = {
        use id <- decode.field("id", decode.string)
        use offset <- decode.field("offset", decode.int)
        use limit <- decode.field("limit", decode.int)
        decode.success(#(id, offset, limit))
      }
      use #(id, offset, limit) <- result.try(
        decode.run(args, decoder)
        |> result.replace_error(#(
          "invalid",
          "expected command id, byte offset and limit",
        )),
      )
      use #(text, next) <- result.try(
        context.read_shell_output(id, offset, limit)
        |> result.map_error(fn(reason) { #("shell_output", reason) }),
      )
      Ok(
        json.object([
          #("text", json.string(text)),
          #("next_offset", json.nullable(next, json.int)),
        ]),
      )
    }
    _ -> Error(#("invalid", "unknown user shell output operation"))
  }
}

/// An unusable `timeout_ms` still saves the code, so the model reruns it with
/// `cells.run(id)` instead of resending the source.
///
/// Storage failure is `Fatal` rather than a refusal: a cell whose source or
/// outcome went unrecorded must not be offered back to the model to retry.
fn invoke(
  context: extension.Context,
  arguments: String,
) -> Result(extension.Output, extension.Failure) {
  let decoder = {
    use code <- decode.field("code", decode.string)
    use timeout <- decode.optional_field(
      "timeout_ms",
      Ok(default_timeout_ms),
      decode.one_of(decode.map(decode.int, Ok), [
        decode.map(decode.dynamic, fn(_) { Error(Nil) }),
      ]),
    )
    decode.success(#(code, timeout))
  }
  case json.parse(arguments, decoder) {
    Ok(#(code, timeout)) -> {
      use id <- result.try(
        journal.name_call(
          storage.ledger(context.storage),
          context.session,
          context.call_id,
          code,
        )
        |> result.map_error(extension.Fatal),
      )
      let ran = case timeout {
        Ok(timeout_ms) ->
          python.execute_saved(
            context.kernel,
            id,
            code,
            timeout_ms,
            context.images,
            case
              conversation.acp_marker(
                storage.ledger(context.storage),
                context.session,
              )
            {
              Ok(Some(_)) -> True
              _ -> False
            },
            True,
          )
        Error(Nil) ->
          Error(python.Invalid(
            "timeout_ms must be an integer from 1 to 3600000; the code is saved, rerun it with cells.run(cell_id)",
          ))
      }
      let outcome = result.map(ran, fn(ran) { ran.0 })
      let failed = case ran {
        Ok(#(_, Some(failed))) -> failed
        _ -> id
      }
      let traces =
        list.filter_map(python.events(context.kernel), fn(event) {
          let decoder = {
            use kind <- decode.field("type", decode.string)
            use id <- decode.field("id", decode.string)
            use trace <- decode.field("trace", decode.dynamic)
            decode.success(#(kind, id, trace))
          }
          case json.parse(event, decoder) {
            Ok(#("trace", id, trace)) -> Ok(#(id, trace))
            _ -> Error(Nil)
          }
        })
      use _ <- result.try(
        journal.settle(
          storage.ledger(context.storage),
          id,
          outcome,
          traces,
          Some(#(context.session, code)),
        )
        |> result.map_error(extension.Fatal),
      )
      Ok(outcome_output(context, id, outcome, failed))
    }
    Error(_) ->
      Ok(extension.Output(
        "{\"error\":\"expected code (string) and optional timeout_ms (integer)\"}",
        [],
        True,
      ))
  }
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "python",
    "A persistent Python namespace with saved cell recovery.",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.CommandPlugin([kernel_command()]),
      extension.ClientPlugin([
        client_api.Command(
          "/kernel",
          client_api.Read,
          [],
          client_api.Operation(
            ..client_api.operation_defaults(
              "getSession",
              Get,
              "/sessions/{session_id}",
              200,
            ),
            path: [#("session_id", client_api.Session("/id"))],
            query: [#("tail", client_api.Literal(json.int(0)))],
            result_schema: json.object([
              #("type", json.string("object")),
              #("required", json.array(["kernel", "cursor"], json.string)),
            ]),
          ),
        ),
        // `{action}` names the route: kernel/upgrade or kernel/restart.
        client_api.Command(
          "/kernel",
          client_api.Mutation,
          [
            client_api.Field(
              ..client_api.choice_field("action", True, kernel_actions),
              description: kernel_action_description,
            ),
          ],
          client_api.Operation(
            ..client_api.operation_defaults(
              "kernelAction",
              Post,
              "/sessions/{session_id}/kernel/{action}",
              200,
            ),
            path: [
              #("session_id", client_api.Session("/id")),
              #("action", client_api.Form("/action")),
            ],
            result_schema: json.object([
              #("type", json.string("object")),
              #("required", json.array(["old_kernel_id"], json.string)),
            ]),
          ),
        ),
      ]),
      extension.ContextPlugin(place.context),
      extension.ToolPlugin(
        "Independent work starts together, not one after another: await parallel(a, b, ...) awaits several calls or run() handles at once and returns their results in order (return_exceptions=True keeps the successes). Await only when the next step needs the result. One cell can carry a whole chain: when you already know each next step, search, fetch, parse and check in the same cell instead of spending a tool call per step; split only where you need to read a result before deciding what to do. cells.read/info/trace and cells.run (saved-source repair) are async; output.read and output.list are synchronous, and awaiting them also works. cells.last_id is the id of the copy the latest cells.run saved, even when that run raised, and await cells.list(limit=20) lists this session's cells newest first with their status and first line, even after their output has rolled out. output.read(id, offset=0, limit=4000) reads a page of a cell's or job's retained output (at most 65536 bytes); offset and limit may be positional. output.list() names every retained channel, which is also how to find earlier cells: cells, background jobs, and 'native' for bytes written to fd 1/2 while no cell was running. show_image(source, *sources) is the default way to return PNG, JPEG, or WebP images (bytes or file paths) with this cell's result; at most 4 images and 5 MiB attach per cell. Overflow images that fit an empty cell are saved, and the returned Text names each path: use show_image(path) in another cell. A single image over 5 MiB raises; downscale or crop it. display(content, title='', description='') shows text, code, or diffs directly to the user in the transcript (folding long blocks); use display() to show any diffs, text, or files you want the user to see rather than repeating them in your reply, which saves tokens. When a turn needs no answer from you (a letter, a job or cell notice, an event), await no_reply(reason='') and end it with no text: albedo will not ask you for one, and the reason is only for you. Begin each python cell with a one-line # comment saying what the cell is for, in your own words, up to about 20 words. The user sees it as the cell's title. For example: `# find which go files label python cells and whether they skip comment lines`",
        [extension.Tool(definition(), invoke, recover)],
        [],
        [
          #("cells", fn(context: host.Context, method, args) {
            cells.handle(
              context.storage,
              context.inbox,
              context.session,
              context.session_state,
              method,
              args,
            )
          }),
          #("user_shell_output", read_shell_output),
        ],
      ),
      extension.ScopedManagedPlugin(fn(_, _, workspace) {
        Ok(
          extension.Managed(..extension.empty(), routes: [
            #("session", fn(_, method, args) {
              cells.session(workspace, method, args)
            }),
          ]),
        )
      }),
    ],
    // The kernel's tables, cleanup and startup reconciliation are the
    // runtime's: a session without this tool still runs a kernel.
    extension.no_initialise,
    tables: [],
    reads: [],
    uses:,
  )
}

const kernel_actions = ["upgrade", "restart"]

const model_restart_only =
  "the model may only restart a child's or peer's kernel: /kernel restart <session>"

const kernel_action_description =
  "upgrade keeps variables on current code; restart starts an empty kernel"

/// `/kernel` shows whether the session's kernel runs older code than the
/// daemon; `/kernel upgrade` swaps it now, past its live jobs, and
/// `/kernel restart` replaces it with an empty one, or another session's when
/// given one. The model may read the status and restart its own children's and
/// peers' kernels, but not upgrade or restart its own.
fn kernel_command() -> command.Command {
  command.Command(
    "/kernel",
    "Show whether this session's python kernel is older than the daemon's bundle or modules, upgrade it now (the namespace carries over, live jobs stop), or restart it (the running turn stops, variables and jobs end). restart <session> restarts another session's kernel; the model may show the status, and restart only its own children's and peers' kernels, e.g. a child whose kernel stopped answering.",
    [
      command.Argument(
        "action",
        kernel_action_description <> ", or omit to show",
        False,
        kernel_actions,
      ),
      command.Argument(
        "session",
        "with restart, the session whose kernel to restart: an id, or a child's or peer's name",
        False,
        [],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: command.Context, caller, args) {
      let action = dict.get(args, "action") |> result.unwrap("")
      let session = dict.get(args, "session") |> result.unwrap("")
      case action, session, caller {
        "restart", "", command.UserCall -> ctx.state(command.KernelRestart)
        "restart", "", command.ModelCall -> Error(model_restart_only)
        "restart", _, _ -> ctx.state(command.KernelRestartOf(session, caller))
        "", "", _ -> ctx.state(command.KernelReport)
        _, _, command.ModelCall -> Error(model_restart_only)
        "upgrade", "", _ -> ctx.state(command.KernelUpgrade)
        "", _, _ | "upgrade", _, _ -> Error("only restart takes a session")
        other, _, _ ->
          Error(
            "unknown kernel action "
            <> other
            <> "; available: "
            <> string.join(kernel_actions, ", "),
          )
      }
      |> result.map(command.Data)
    },
  )
}

/// The cell's JSON result with its images beside it. An image the provider
/// would refuse stays back and is reported with the unreadable ones, so the
/// model can show a smaller one instead.
fn outcome_output(
  context: extension.Context,
  id: String,
  outcome: Result(python.Outcome, python.Error),
  failed: String,
) -> extension.Output {
  let limits = context.images
  let outcome =
    result.map(outcome, fn(outcome) {
      let #(images, refusals) =
        list.fold_right(outcome.images, #([], []), fn(kept, image) {
          case types.image_refusal(limits, image) {
            Some(reason) -> #(kept.0, [reason, ..kept.1])
            None -> #([image, ..kept.0], kept.1)
          }
        })
      python.Outcome(
        ..outcome,
        images: images,
        image_errors: list.append(outcome.image_errors, refusals),
      )
    })
  let images = case outcome {
    Ok(outcome) -> outcome.images
    Error(_) -> []
  }
  let repair = case outcome {
    Ok(python.Outcome(status: python.Failed, ..)) ->
      case journal.get(storage.ledger(context.storage), failed) {
        Ok(cell) if cell.session == context.session ->
          case repair_note(cell) {
            Some(note) -> [#("repair", json.string(note))]
            None -> []
          }
        _ -> []
      }
    _ -> []
  }
  let busy = case python.observation(context.kernel) {
    Ok(observed) -> observed.busy
    Error(_) -> False
  }
  extension.Output(
    json.to_string(outcome_json(id, outcome, repair, busy)),
    images,
    case outcome {
      Ok(python.Outcome(status: python.Succeeded, ..)) -> False
      Ok(python.Outcome(status: python.Backgrounded, ..)) -> False
      _ -> True
    },
  )
}

fn outcome_json(
  id: String,
  outcome: Result(python.Outcome, python.Error),
  repair: List(#(String, json.Json)),
  busy: Bool,
) -> json.Json {
  case outcome {
    Ok(outcome) ->
      json.object([
        #("cell_id", json.string(id)),
        #("status", json.string(python.status_name(outcome.status))),
        #("duration", json.nullable(outcome.duration, json.float)),
        #("output", json.string(outcome.output)),
        #("value", json.string(outcome.value)),
        #("truncated", json.bool(outcome.truncated)),
        ..list.append(repair, case outcome.image_errors {
          [] -> []
          errors -> [#("image_errors", json.array(errors, json.string))]
        })
      ])
    Error(error) -> failure(id, reason(error, busy))
  }
}

/// How to fix the saved cell an error came from in place, written here from
/// the journal rather than by the kernel, so code the cell imported cannot
/// reword it. A cell under 10 lines, or an unstarted cell with degenerate
/// source, gets none.
fn repair_note(cell: journal.Cell) -> Option(String) {
  let lines = list.length(string.split(string.trim_end(cell.source), "\n"))
  let run = "await cells.run('" <> cell.id <> "', replacements=[(old, new)]"
  case lines >= 10, cell.started {
    False, _ -> None
    True, True ->
      Some(
        int.to_string(lines)
        <> " lines; fix it in place with "
        <> run
        <> ", allow_partial=True), which reruns the lines before the failure too",
      )
    True, False ->
      case replay.degenerate_python_source(cell.source) {
        True -> None
        False ->
          Some(
            int.to_string(lines)
            <> " lines; fix it in place with "
            <> run
            <> ")",
          )
      }
  }
}

/// The cell id and why it could not run, as the tool reports a failure.
fn failure(id: String, message: String) -> json.Json {
  json.object([
    #("cell_id", json.string(id)),
    #("error", json.string(message)),
  ])
}

fn reason(error: python.Error, busy: Bool) -> String {
  case error {
    python.Detached if busy ->
      "the python kernel is busy and has not answered since the daemon restarted, so the cell is still waiting for it; its result is saved when the kernel answers, and the user can replace the kernel with /kernel restart. Check await cells.info(id) before rerunning anything"
    python.Busy -> "session is already executing a cell"
    python.Lost ->
      "kernel lost: the python kernel restarted or disconnected, so earlier variables are no longer in memory; check any side effects before re-running code"
    python.Unavailable(message) | python.Invalid(message) -> message
    python.Detached ->
      "the kernel was out of reach past the deadline; the cell may still be running there and its result is saved when the kernel is back. Check await cells.info(id) before rerunning anything"
  }
}

/// A claimed result, journaled as the kernel's own report would be. That
/// report may land first, which leaves the journal as it is.
fn claimed(
  context: extension.Context,
  id: String,
  outcome: python.Outcome,
) -> Result(python.Outcome, python.Error) {
  let _ =
    journal.settle(storage.ledger(context.storage), id, Ok(outcome), [], None)
  Ok(outcome)
}

fn recover(context: extension.Context) -> option.Option(extension.Output) {
  // The id invoke saved the cell under: begin_call's session <> "/" <> call_id,
  // or qualified with a nonce when an upstream provider reuses call ids.
  let base_id = context.session <> "/" <> context.call_id
  let cell = journal.find_call(storage.ledger(context.storage), base_id)
  let id = case cell {
    Ok(cell) -> cell.id
    Error(_) -> base_id
  }
  let outcome = case cell {
    Ok(journal.Cell(outcome: Some(outcome), ..)) -> Some(outcome)
    // A result the kernel has not journaled yet: it may have ended while no
    // daemon listened, with its done frame still on the way.
    Ok(_) ->
      option.map(python.claim(context.kernel, id), claimed(context, id, _))
    Error(_) -> None
  }
  Some(case outcome {
    Some(outcome) -> outcome_output(context, id, outcome, id)
    None ->
      failure(
        id,
        "interrupted; outcome unknown. Check the saved cell and any side effects before re-running.",
      )
      |> json.to_string
      |> extension.text
  })
}

/// The host capabilities this extension uses: it posts kernel notices, reads
/// and changes session state, and reads the session's shell output.
pub const uses = [
  capability.Inbox,
  capability.SessionState,
  capability.ShellOutput,
]
