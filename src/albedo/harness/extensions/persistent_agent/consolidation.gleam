//// Which memories a consolidation pass merges, and how long each merge may
//// be. Older life grows lossier by level: four memories of one level merge
//// into one a level up, so a memory is rewritten once per level it climbs
//// rather than at every consolidation. These functions read only sizes and
//// levels; the extension reads the graph and saves what the merges write.

import gleam/int
import gleam/list

/// A memory on the frontier, oldest first: its node id, its level (its
/// graph depth: a written memory is 0, a merge one above the highest it
/// joined), its estimated tokens, and whether it is already a rewrite of one
/// memory alone.
pub type Memory {
  Memory(id: Int, level: Int, tokens: Int, alone: Bool)
}

/// The merges a round may still try. A failed group of four falls back to
/// pairs for the rest of the round, and a failed pair ends it.
pub type Sizes {
  Groups
  Pairs
  Done
}

/// How many memories of one level merge into one a level up.
pub const group = 4

/// One batch a pass merges and the estimated tokens its merge should write.
pub type Merge {
  Merge(batch: List(Memory), target: Int)
}

/// The estimated tokens a merge of memories taking `tokens` should write:
/// half of them, never more than `cap`.
pub fn target(tokens: Int, cap: Int) -> Int {
  int.min(tokens / 2, cap)
}

/// `target`, cut to `room` so the merge fits the budget, but never under a
/// quarter of `tokens`.
fn fitted(tokens: Int, cap: Int, room: Int) -> Int {
  int.min(target(tokens, cap), int.max(room, tokens / 4))
}

/// A memory written before merges had a length target, or under a larger
/// budget, can be far past what a merge may write; past half as much again
/// as `cap`, or as the `aim` its round brings every memory down to, it is
/// rewritten alone, once.
pub fn oversized(memory: Memory, cap: Int, aim: Int) -> Bool {
  !memory.alone && memory.tokens > int.min(cap, aim) * 3 / 2
}

/// What `batch` takes, in estimated tokens.
pub fn tokens(batch: List(Memory)) -> Int {
  list.fold(batch, 0, fn(total, memory) { total + memory.tokens })
}

/// The merges one pass makes side by side while `memories` take more than
/// `budget`, at most `width` of them and oldest first, until what they save
/// brings `memories` down to `aim`: each oversized memory alone and each run
/// of `group` consecutive memories of one level; when none of those is left,
/// adjacent pairs of one level, and then of any levels. A batch that `failed`
/// already is never taken, nor one holding a memory `written` by this
/// compaction, so a memory climbs at most one level per compaction. A batch
/// touching the newest group of written memories is taken only when nothing
/// older can merge and this compaction has written nothing yet, so recent
/// memories stay as they were written while older ones remain to
/// consolidate.
///
/// Each merge asks for half its batch (see `target`). When that would leave
/// more than `budget` even after every older memory still free to pair
/// saved half, the merges share what the budget leaves by size instead,
/// never under a quarter of their batch (see `fitted`).
pub fn plan(
  memories: List(Memory),
  budget: Int,
  aim: Int,
  cap: Int,
  sizes: Sizes,
  width: Int,
  failed: List(List(Int)),
  written: List(Int),
) -> List(Merge) {
  let held = tokens(memories)
  let skip = fn(batch) {
    let ids = ids(batch)
    list.contains(failed, ids) || list.any(ids, list.contains(written, _))
  }
  let newest = newest_group(memories)
  let older = fn(batch) {
    skip(batch) || list.any(batch, list.contains(newest, _))
  }
  let take = fn(refuse) {
    choose(
      batches(memories, cap, aim, sizes, refuse),
      held - aim,
      cap,
      width,
      0,
      [],
    )
  }
  let chosen = case held > budget {
    False -> []
    True ->
      case take(older), written {
        [], [] -> take(skip)
        chosen, _ -> chosen
      }
  }
  let merged = tokens(list.flatten(chosen))
  let halves =
    list.fold(chosen, 0, fn(total, batch) { total + target(tokens(batch), cap) })
  let taken = list.flat_map(chosen, ids)
  let later =
    pairs(memories, fn(batch) {
      older(batch) || list.any(ids(batch), list.contains(taken, _))
    })
  let room = budget - held + merged + tokens(list.flatten(later)) / 2
  list.map(chosen, fn(batch) {
    case halves > room {
      False -> Merge(batch, target(tokens(batch), cap))
      True ->
        Merge(batch, fitted(tokens(batch), cap, room * tokens(batch) / merged))
    }
  })
}

/// The newest group of written memories: the trailing level-0 memories,
/// grouped in fours from the oldest of them, keep their last group, whole or
/// still forming.
fn newest_group(memories: List(Memory)) -> List(Memory) {
  let run =
    list.reverse(memories)
    |> list.take_while(fn(memory) { memory.level == 0 })
    |> list.reverse
  list.drop(run, { list.length(run) - 1 } / group * group)
}

fn ids(batch: List(Memory)) -> List(Int) {
  list.map(batch, fn(memory) { memory.id })
}

/// The candidate batches of one kind, oldest first: oversized memories
/// alone and runs of `group`, or failing those, pairs of one level, or
/// failing those, any pairs.
fn batches(
  memories: List(Memory),
  cap: Int,
  aim: Int,
  sizes: Sizes,
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  case sizes {
    Done -> []
    _ ->
      case primary(memories, cap, aim, sizes == Groups, skip) {
        [] ->
          case level_pairs(memories, skip) {
            [] -> pairs(memories, skip)
            found -> found
          }
        found -> found
      }
  }
}

/// Oversized memories alone and, with `groups`, runs of `group` memories of
/// one level, oldest first and none overlapping.
fn primary(
  memories: List(Memory),
  cap: Int,
  aim: Int,
  groups: Bool,
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  case memories {
    [] -> []
    [memory, ..rest] ->
      case oversized(memory, cap, aim) && !skip([memory]) {
        True -> [[memory], ..primary(rest, cap, aim, groups, skip)]
        False -> {
          let run = list.take(memories, group)
          case groups && same_level(run) && !skip(run) {
            True -> [
              run,
              ..primary(list.drop(memories, group), cap, aim, groups, skip)
            ]
            False -> primary(rest, cap, aim, groups, skip)
          }
        }
      }
  }
}

fn same_level(run: List(Memory)) -> Bool {
  case run {
    [first, ..] ->
      list.length(run) == group
      && list.all(run, fn(memory) { memory.level == first.level })
    [] -> False
  }
}

/// Adjacent pairs of one level, oldest first, none overlapping.
fn level_pairs(
  memories: List(Memory),
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  case memories {
    [first, second, ..rest] ->
      case first.level == second.level && !skip([first, second]) {
        True -> [[first, second], ..level_pairs(rest, skip)]
        False -> level_pairs([second, ..rest], skip)
      }
    _ -> []
  }
}

/// Consecutive pairs of any levels from the oldest memory on.
fn pairs(
  memories: List(Memory),
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  case memories {
    [first, second, ..rest] ->
      case skip([first, second]) {
        False -> [[first, second], ..pairs(rest, skip)]
        True -> pairs([second, ..rest], skip)
      }
    _ -> []
  }
}

fn choose(
  candidates: List(List(Memory)),
  need: Int,
  cap: Int,
  width: Int,
  saved: Int,
  chosen: List(List(Memory)),
) -> List(List(Memory)) {
  case candidates {
    _ if saved >= need || width <= 0 -> list.reverse(chosen)
    [] -> list.reverse(chosen)
    [batch, ..rest] -> {
      let size = tokens(batch)
      let saved = saved + size - target(size, cap)
      choose(rest, need, cap, width - 1, saved, [batch, ..chosen])
    }
  }
}
