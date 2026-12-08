//// The session's hooks around a fold: PreCompact's context, at most 4000
//// characters of it, steers the fold's summaries, merges and notes
//// rewrites, and PostCompact hears what the fold left. Neither can stop the
//// fold, so a block or halt is shown to the user and dropped.

import albedo/model_loop/model_request
import albedo/observation/events as view
import albedo/runtime
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/hook
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Where the hooks' notes and progress go.
pub type Session {
  Session(
    prepared: runtime.Prepared,
    publish: fn(view.Event) -> Bool,
    report: fn(compaction.ProgressUpdate) -> Nil,
  )
}

pub fn lifecycle(
  session: Session,
  trigger: hook.CompactionTrigger,
  history_items: Int,
) -> compaction.Lifecycle {
  compaction.Lifecycle(
    before: fn(folding: compaction.Folding) {
      ask(
        session,
        hook.PreCompact(
          folding.strategy,
          trigger,
          history_items,
          tokens(folding.shown),
          fn(running) {
            stage(session, case running {
              hook.Started(name) -> compaction.PreCompactHook(name)
              hook.Finished -> compaction.Preparing
            })
          },
        ),
      )
      |> string.join("\n\n")
      |> model_request.bounded(4000, "\n[remainder omitted]")
      |> string.trim
      |> fn(text) {
        case text {
          "" -> None
          _ -> Some(text)
        }
      }
    },
    after: fn(
      folding: compaction.Folding,
      committed: Option(compaction.Prepared),
    ) {
      let _context =
        ask(
          session,
          hook.PostCompact(
            folding.strategy,
            trigger,
            tokens(folding.shown),
            tokens(committed),
            option.map(committed, fn(value) { value.folds }),
            option.map(committed, fn(value) { list.length(value.inputs) }),
            fn(running) {
              case running {
                hook.Started(name) ->
                  stage(session, compaction.PostCompactHook(name))
                hook.Finished -> Nil
              }
            },
          ),
        )
      Nil
    },
  )
}

fn stage(session: Session, stage: compaction.ProgressStage) -> Nil {
  session.report(compaction.StageStarted(stage, None))
}

fn tokens(prepared: Option(compaction.Prepared)) -> Option(Int) {
  prepared
  |> option.then(fn(value) { value.observation })
  |> option.then(fn(value) { value.size })
  |> option.map(size.total_tokens)
}

fn ask(session: Session, event: hook.Event) -> List(String) {
  let verdict = runtime.hook(session.prepared, event).verdict
  let refusal =
    option.or(verdict.halt, verdict.block)
    |> option.map(fn(reason) { "compaction hook cannot block: " <> reason })
  list.append(verdict.notes, option.values([refusal]))
  |> list.each(fn(text) { session.publish(view.note("hook", text)) })
  case refusal {
    Some(_) -> []
    None -> verdict.context
  }
}
