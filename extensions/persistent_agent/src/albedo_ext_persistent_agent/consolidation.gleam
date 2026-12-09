//// Which memories a consolidation pass merges, and how long each merge may
//// be. Older life grows lossier by level: four memories of one level merge
//// into one a level up, so a memory is rewritten once per level it climbs
//// rather than at every consolidation. These functions read levels and the
//// memories' sizes; the extension reads the graph, sizes the memories and
//// saves what the merges write.

import albedo_model/size
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result

/// A memory on the frontier, oldest first: its node id and its level (its
/// graph depth: a written memory is 0, a merge one above the highest it
/// joined).
pub type Memory {
  Memory(id: Int, level: Int)
}

/// How big the memories are: `held`, all of them, and `of`, a batch of them
/// (see `size`: provider numbers where they exist, labelled estimates
/// where none does).
pub type Sized(e) {
  Sized(held: size.Total, of: fn(List(Memory)) -> Result(size.Total, e))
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

/// How long a merge is asked to be, against the memories it joins.
pub type Length {
  Half
  Third
  Quarter
}

/// One batch a pass merges and how long its merge should be.
pub type Merge {
  Merge(batch: List(Memory), length: Length)
}

/// The tokens a merge of memories counted at `tokens` should come to: half
/// of them, never more than `cap`.
pub fn target(tokens: Int, cap: Int) -> Int {
  int.min(tokens / 2, cap)
}

/// `target`, cut to `room` so the merge fits the budget, but never under a
/// quarter of `tokens`.
fn fitted(tokens: Int, cap: Int, room: Int) -> Int {
  int.min(target(tokens, cap), int.max(room, tokens / 4))
}

/// The longest `Length` that keeps a merge of `tokens` within `wanted`.
fn length(tokens: Int, wanted: Int) -> Length {
  case wanted * 2 >= tokens, wanted * 3 >= tokens {
    True, _ -> Half
    False, True -> Third
    False, False -> Quarter
  }
}

/// The merges one pass makes side by side while the memories take more than
/// `budget` by their `trusted` size, at most `width` of them and oldest first,
/// until what they save brings the memories down to `aim`: each run of
/// `group` consecutive memories of one level; when none is left, adjacent
/// pairs of one level, and then of any levels. A batch that `failed` already
/// is never taken, nor one holding a memory `written` by this compaction, so
/// a memory climbs at most one level per compaction. A batch touching the
/// newest group of written memories is taken only when that group is the
/// whole frontier and this compaction has written nothing yet. A pass sizes the
/// batches it takes and, once, the memories it leaves.
///
/// Each merge asks for half its batch, at most `cap` (see `target`). When
/// that would leave more than `budget` even after every older memory not
/// taken saved half, the merges share what the budget leaves by size
/// instead, never under a quarter of their batch (see `fitted`).
pub fn plan(
  memories: List(Memory),
  sized: Sized(e),
  budget: Int,
  aim: Int,
  cap: Int,
  sizes: Sizes,
  width: Int,
  failed: List(List(Int)),
  written: List(Int),
) -> Result(List(Merge), e) {
  let held = size.total_tokens(sized.held)
  let count = fn(batch) { sized.of(batch) |> result.map(size.total_tokens) }
  case trusted(sized.held) > budget {
    True -> {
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
          candidates(memories, sizes, refuse),
          count,
          held - aim,
          cap,
          width,
          0,
          [],
        )
      }
      // The newest group merges only when it is all there is, as for a
      // session whose memories have only just passed the budget.
      use chosen <- result.try(case newest == memories, written {
        True, [] -> take(skip)
        _, _ -> take(older)
      })
      size_merges(chosen, memories, older, count, budget, held, cap)
    }
    False -> Ok([])
  }
}

fn size_merges(
  chosen: List(#(List(Memory), Int)),
  memories: List(Memory),
  older: fn(List(Memory)) -> Bool,
  count: fn(List(Memory)) -> Result(Int, e),
  budget: Int,
  held: Int,
  cap: Int,
) -> Result(List(Merge), e) {
  let merged = list.fold(chosen, 0, fn(total, entry) { total + entry.1 })
  let halves =
    list.fold(chosen, 0, fn(total, entry) { total + target(entry.1, cap) })
  let taken = list.flat_map(chosen, fn(entry) { ids(entry.0) })
  use resting <- result.try(
    list.filter(memories, fn(memory) {
      older([memory]) || list.contains(taken, memory.id)
    })
    |> count,
  )
  let room = budget - held + merged + { held - resting } / 2
  Ok(
    list.map(chosen, fn(entry) {
      let #(batch, size) = entry
      case halves > room {
        False -> Merge(batch, length(size, target(size, cap)))
        True ->
          Merge(batch, length(size, fitted(size, cap, room * size / merged)))
      }
    }),
  )
}

/// The tokens of `total` a budget may act on: what providers measured, and
/// estimates only once their correction has settled from reported usage.
/// A provisional estimate, such as memories written before sizes were
/// linked on a route that has reported little yet, never starts a
/// consolidation by itself.
pub fn trusted(total: size.Total) -> Int {
  case total.correction {
    Some(size.Calibrated(_)) -> size.total_tokens(total)
    _ -> total.measured
  }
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

/// The candidate batches, oldest first: runs of `group`, or failing those,
/// pairs of one level, or failing those, any pairs.
fn candidates(
  memories: List(Memory),
  sizes: Sizes,
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  let groups = case sizes {
    Groups -> runs(memories, skip)
    _ -> []
  }
  case sizes, groups {
    Done, _ -> []
    _, [_, ..] -> groups
    _, [] ->
      case level_pairs(memories, skip) {
        [] -> pairs(memories, skip)
        found -> found
      }
  }
}

/// Runs of `group` consecutive memories of one level, none overlapping.
fn runs(
  memories: List(Memory),
  skip: fn(List(Memory)) -> Bool,
) -> List(List(Memory)) {
  case memories {
    [] -> []
    [_, ..rest] -> {
      let run = list.take(memories, group)
      case same_level(run) && !skip(run) {
        True -> [run, ..runs(list.drop(memories, group), skip)]
        False -> runs(rest, skip)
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

/// Candidates oldest first, each with its count, until what their merges
/// save covers `need` or `width` are taken. Only what is taken is counted.
fn choose(
  candidates: List(List(Memory)),
  tokens: fn(List(Memory)) -> Result(Int, e),
  need: Int,
  cap: Int,
  width: Int,
  saved: Int,
  chosen: List(#(List(Memory), Int)),
) -> Result(List(#(List(Memory), Int)), e) {
  case candidates {
    _ if saved >= need || width <= 0 -> Ok(list.reverse(chosen))
    [] -> Ok(list.reverse(chosen))
    [batch, ..rest] -> {
      use size <- result.try(tokens(batch))
      let saved = saved + size - target(size, cap)
      choose(rest, tokens, need, cap, width - 1, saved, [
        #(batch, size),
        ..chosen
      ])
    }
  }
}
