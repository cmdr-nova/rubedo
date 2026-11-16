//// Which memories persistent-agent merges. The rules only show over many
//// folds and levels, and in what a merge is asked to write, which a fake
//// provider run reaches only a few steps of.

import albedo/harness/extensions/persistent_agent/consolidation.{
  Done, Groups, Half, Memory, Merge, Pairs, Quarter, Sized, Third,
}
import albedo/harness/size
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should

const cap = 8000

/// Memories `ids` of `level`, each counted at `tokens`.
fn memories(
  ids: List(Int),
  level: Int,
  tokens: Int,
) -> List(#(consolidation.Memory, Int)) {
  list.map(ids, fn(id) { #(Memory(id, level), tokens) })
}

fn written(ids: List(Int)) -> List(#(consolidation.Memory, Int)) {
  memories(ids, 0, 3000)
}

/// The merges planned for `sized` under `budget` and `aim`, with a count
/// that refuses any batch holding a memory in `uncountable`.
fn plan_with(
  sized: List(#(consolidation.Memory, Int)),
  budget: Int,
  aim: Int,
  width: Int,
  failed: List(List(Int)),
  merged: List(Int),
  uncountable: List(Int),
) -> Result(List(consolidation.Merge), Nil) {
  let tokens =
    dict.from_list(list.map(sized, fn(entry) { #({ entry.0 }.id, entry.1) }))
  let count = fn(batch: List(consolidation.Memory)) {
    case list.any(batch, fn(memory) { list.contains(uncountable, memory.id) }) {
      True -> Error(Nil)
      False ->
        Ok(
          measured(
            list.fold(batch, 0, fn(total, memory) {
              total + { dict.get(tokens, memory.id) |> unwrap }
            }),
          ),
        )
    }
  }
  let all = list.map(sized, fn(entry) { entry.0 })
  let held = list.fold(sized, 0, fn(total, entry) { total + entry.1 })
  consolidation.plan(
    all,
    Sized(measured(held), count),
    budget,
    aim,
    cap,
    Groups,
    width,
    failed,
    merged,
  )
}

fn measured(tokens: Int) -> size.Total {
  size.Total(tokens, False, 0, None)
}

fn unwrap(value: Result(Int, Nil)) -> Int {
  case value {
    Ok(tokens) -> tokens
    Error(Nil) -> 0
  }
}

fn plan(
  sized: List(#(consolidation.Memory, Int)),
  budget: Int,
  aim: Int,
) -> List(consolidation.Merge) {
  let assert Ok(merges) = plan_with(sized, budget, aim, 4, [], [], [])
  merges
}

fn ids(merges: List(consolidation.Merge)) -> List(List(Int)) {
  list.map(merges, fn(merge) { list.map(merge.batch, fn(memory) { memory.id }) })
}

fn lengths(merges: List(consolidation.Merge)) -> List(consolidation.Length) {
  list.map(merges, fn(merge) { merge.length })
}

fn batch(ids: List(Int), level: Int) -> List(consolidation.Memory) {
  list.map(ids, Memory(_, level))
}

pub fn the_oldest_run_of_four_of_one_level_merges_test() -> Nil {
  [#(Memory(9, 1), 6000), ..written([1, 2, 3, 4, 5, 6])]
  |> plan(23_999, 23_999)
  |> ids
  |> should.equal([[1, 2, 3, 4]])
}

pub fn a_pass_takes_runs_until_their_savings_cover_the_need_test() -> Nil {
  let sized = written([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13])
  // Each run of four saves half its 12000 tokens.
  plan(sized, 38_999, 32_000)
  |> ids
  |> should.equal([[1, 2, 3, 4], [5, 6, 7, 8]])
  let assert Ok(merges) = plan_with(sized, 38_999, 9000, 2, [], [], [])
  list.length(merges) |> should.equal(2)
}

pub fn without_a_group_pairs_of_one_level_come_before_any_pair_test() -> Nil {
  list.append(
    [#(Memory(1, 2), 8000), ..memories([2, 3, 4], 1, 3000)],
    written([5]),
  )
  |> plan(19_999, 19_998)
  |> ids
  |> should.equal([[2, 3]])
  [#(Memory(1, 2), 8000), #(Memory(2, 1), 6000)]
  |> plan(13_999, 13_998)
  |> ids
  |> should.equal([[1, 2]])
}

pub fn a_failed_group_falls_back_to_pairs_and_a_failed_pair_ends_test() -> Nil {
  let all = batch([1, 2, 3, 4], 0)
  let count = fn(batch: List(consolidation.Memory)) -> Result(size.Total, Nil) {
    Ok(measured(list.length(batch) * 3000))
  }
  let counted = Sized(measured(12_000), count)
  consolidation.plan(all, counted, 11_999, 11_998, cap, Pairs, 4, [], [])
  |> should.equal(Ok([Merge(batch([1, 2], 0), Half)]))
  consolidation.plan(all, counted, 11_999, 11_998, cap, Done, 4, [], [])
  |> should.equal(Ok([]))
  // A batch that already failed is passed over, not retried.
  consolidation.plan(all, counted, 11_999, 11_998, cap, Pairs, 4, [[1, 2]], [])
  |> should.equal(Ok([Merge(batch([2, 3], 0), Half)]))
}

pub fn a_merge_asks_for_half_its_batch_within_the_cap_test() -> Nil {
  consolidation.target(12_000, cap) |> should.equal(6000)
  consolidation.target(40_000, cap) |> should.equal(cap)
  // The aim a pass cannot reach does not push a merge below half: two of
  // four groups fit the width, and a later pass or compaction frees the rest.
  let sized = written([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])
  let assert Ok(merges) = plan_with(sized, 40_000, 24_000, 2, [], [], [])
  lengths(merges) |> should.equal([Half, Half])
  // Past twice the cap, half would run past it.
  list.append(memories([1, 2, 3, 4], 0, 5000), memories([5], 0, 100))
  |> plan(20_099, 12_000)
  |> lengths
  |> should.equal([Third])
}

pub fn consolidation_stops_at_the_budget_not_the_aim_test() -> Nil {
  written([1, 2, 3, 4]) |> plan(12_000, 7200) |> should.equal([])
  written([1, 2, 3, 4]) |> plan(11_999, 7200) |> lengths |> should.equal([Half])
}

pub fn a_failed_count_fails_the_plan_test() -> Nil {
  let sized = list.append(memories([1, 2], 1, 2000), written([3, 4, 5, 6]))
  plan_with(sized, 10_000, 6000, 4, [], [], [1])
  |> should.equal(Error(Nil))
}

pub fn a_memory_merged_this_compaction_is_not_merged_again_test() -> Nil {
  // Pass one wrote 20 to 23 from sixteen leaves; pass two leaves them be.
  let assert Ok(merges) =
    plan_with(
      memories([20, 21, 22, 23], 1, 4500),
      10_000,
      6000,
      4,
      [],
      [20, 21, 22, 23],
      [],
    )
  merges |> should.equal([])
  // Nor in a batch with older memories.
  let assert Ok(merges) =
    plan_with(
      [#(Memory(20, 1), 12_000), ..written([1, 2, 3, 4, 5])],
      6000,
      3600,
      4,
      [],
      [20],
      [],
    )
  ids(merges) |> should.equal([[1, 2, 3, 4]])
}

pub fn the_newest_memories_merge_only_when_they_are_all_there_is_test() -> Nil {
  // The newest four leaves are the only group, but two older memories of one
  // level can pair, so the leaves stay as they were written. The pair cannot
  // bring them under the budget, so it asks for as little as it may.
  list.append(memories([1, 2], 1, 2000), written([3, 4, 5, 6]))
  |> plan(10_000, 6000)
  |> should.equal([Merge(batch([1, 2], 1), Quarter)])
  // One older memory cannot merge alone, but its being there keeps the
  // newest group as written, even over the budget.
  [#(Memory(9, 1), 6000), ..written([3, 4, 5, 6])]
  |> plan(10_000, 6000)
  |> should.equal([])
  // Once this compaction has merged, a batch touching the newest group waits
  // for the next one, even when the group is all there is.
  let assert Ok(merges) =
    plan_with(written([3, 4, 5, 6]), 10_000, 6000, 4, [], [9], [])
  merges |> should.equal([])
}

pub fn a_merge_fits_the_budget_when_nothing_else_can_test() -> Nil {
  // tansy: memoryTokens 4000 aims at 2400. The four memories are the newest
  // group and all there is, so they merge. Half of them would
  // leave 6000, so the merge asks for what fits: 4000 of 12000, a third.
  written([1, 2, 3, 4])
  |> plan(4000, 2400)
  |> should.equal([Merge(batch([1, 2, 3, 4], 0), Third)])
  // Merges side by side share what the budget leaves by size: 3500 of 12000
  // each, a quarter or more.
  written([1, 2, 3, 4, 5, 6, 7, 8, 9])
  |> plan(10_000, 6000)
  |> lengths
  |> should.equal([Quarter, Quarter])
  // Never under a quarter of the batch, even when a memory merged earlier in
  // this compaction leaves the group no room at all.
  let assert Ok(merges) =
    plan_with(
      [
        #(Memory(20, 1), 3000),
        ..list.append(memories([1, 2, 3, 4], 0, 1000), memories([5], 0, 1000))
      ],
      3000,
      1800,
      4,
      [],
      [20],
      [],
    )
  merges |> should.equal([Merge(batch([1, 2, 3, 4], 0), Quarter)])
}

pub fn only_trusted_sizes_start_a_consolidation_test() -> Nil {
  let all = batch([1, 2, 3, 4], 0)
  let sized = fn(held: size.Total) {
    Sized(held, fn(batch: List(consolidation.Memory)) -> Result(size.Total, Nil) {
      Ok(measured(list.length(batch) * 3000))
    })
  }
  // Memories written before sizes were linked, estimated with a provisional
  // correction: over the budget only by a guess, so nothing merges.
  let provisional =
    size.Total(0, False, 12_000, Some(size.Provisional(1500, 0)))
  consolidation.plan(
    all,
    sized(provisional),
    10_000,
    6000,
    cap,
    Groups,
    4,
    [],
    [],
  )
  |> should.equal(Ok([]))
  // The same estimate once its correction settled from reported usage.
  let calibrated = size.Total(0, False, 12_000, Some(size.Calibrated(1000)))
  consolidation.plan(
    all,
    sized(calibrated),
    10_000,
    6000,
    cap,
    Groups,
    4,
    [],
    [],
  )
  |> result.map(list.length)
  |> should.equal(Ok(1))
  // Measured sizes always count, beside a provisional rest.
  let mixed = size.Total(11_000, False, 1000, Some(size.Provisional(1500, 0)))
  consolidation.plan(all, sized(mixed), 10_000, 6000, cap, Groups, 4, [], [])
  |> result.map(list.length)
  |> should.equal(Ok(1))
}

pub fn trusted_sizes_are_measured_or_calibrated_test() -> Nil {
  consolidation.trusted(size.Total(500, False, 0, None)) |> should.equal(500)
  consolidation.trusted(size.Total(500, False, 300, Some(size.Calibrated(1100))))
  |> should.equal(800)
  consolidation.trusted(size.Total(
    500,
    False,
    300,
    Some(size.Provisional(1500, 2)),
  ))
  |> should.equal(500)
}
