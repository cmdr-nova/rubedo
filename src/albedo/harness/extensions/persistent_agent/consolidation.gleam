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

/// The estimated tokens a merge of memories taking `tokens` should write:
/// half of them, never more than `cap`.
pub fn target(tokens: Int, cap: Int) -> Int {
  int.min(tokens / 2, cap)
}

/// A memory written before merges had a length target can be far past
/// `cap`; past half as much again it is rewritten alone, once.
pub fn oversized(memory: Memory, cap: Int) -> Bool {
  !memory.alone && memory.tokens > cap * 3 / 2
}

/// What `batch` takes, in estimated tokens.
pub fn tokens(batch: List(Memory)) -> Int {
  list.fold(batch, 0, fn(total, memory) { total + memory.tokens })
}

/// The batches one pass merges side by side, at most `width` of them and
/// oldest first, until what they save covers `need`: each oversized memory
/// alone and each run of `group` consecutive memories of one level; when
/// none of those is left, adjacent pairs of one level, and then of any
/// levels. A batch `skip` refuses is never taken.
pub fn plan(
  memories: List(Memory),
  need: Int,
  cap: Int,
  sizes: Sizes,
  width: Int,
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  let take = choose(_, need, cap, width, 0, [])
  case sizes {
    Done -> []
    _ ->
      case take(primary(memories, cap, sizes == Groups, skip)) {
        [] ->
          case take(level_pairs(memories, skip)) {
            [] -> take(pairs(memories, skip))
            chosen -> chosen
          }
        chosen -> chosen
      }
  }
}

/// Oversized memories alone and, with `groups`, runs of `group` memories of
/// one level, oldest first and none overlapping.
fn primary(
  memories: List(Memory),
  cap: Int,
  groups: Bool,
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  case memories {
    [] -> []
    [memory, ..rest] ->
      case oversized(memory, cap) && !skip([memory]) {
        True -> [[memory], ..primary(rest, cap, groups, skip)]
        False -> {
          let run = list.take(memories, group)
          case groups && same_level(run) && !skip(run) {
            True -> [
              run,
              ..primary(list.drop(memories, group), cap, groups, skip)
            ]
            False -> primary(rest, cap, groups, skip)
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
      choose(rest, need, cap, width - 1, saved + size - target(size, cap), [
        batch,
        ..chosen
      ])
    }
  }
}
