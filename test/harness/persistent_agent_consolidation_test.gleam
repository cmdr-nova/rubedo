//// Which memories persistent-agent merges. The rules only show over many
//// folds and levels, and in what a merge is asked to write, which a fake
//// provider run reaches only a few steps of.

import albedo/harness/extensions/persistent_agent/consolidation.{
  Done, Groups, Memory, Merge, Pairs,
}
import gleam/list
import gleeunit/should

const cap = 8000

fn written(ids: List(Int)) -> List(consolidation.Memory) {
  list.map(ids, fn(id) { Memory(id, 0, 3000, False) })
}

fn ids(merges: List(consolidation.Merge)) -> List(List(Int)) {
  list.map(merges, fn(merge) { list.map(merge.batch, fn(memory) { memory.id }) })
}

fn targets(merges: List(consolidation.Merge)) -> List(Int) {
  list.map(merges, fn(merge) { merge.target })
}

/// The merges planned for `memories` just over their budget, with an aim
/// `need` tokens below them, early in a compaction.
fn plan(
  memories: List(consolidation.Memory),
  need: Int,
  sizes: consolidation.Sizes,
  width: Int,
  failed: List(List(Int)),
) -> List(consolidation.Merge) {
  let held = consolidation.tokens(memories)
  consolidation.plan(
    memories,
    held - 1,
    held - need,
    cap,
    sizes,
    width,
    failed,
    [],
  )
}

pub fn the_oldest_run_of_four_of_one_level_merges_test() -> Nil {
  let memories = [Memory(9, 1, 6000, False), ..written([1, 2, 3, 4, 5, 6])]
  plan(memories, 1, Groups, 4, [])
  |> ids
  |> should.equal([[1, 2, 3, 4]])
}

pub fn a_pass_takes_runs_until_their_savings_cover_the_need_test() -> Nil {
  let memories = written([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13])
  // Each run of four saves half its 12000 tokens.
  plan(memories, 7000, Groups, 4, [])
  |> ids
  |> should.equal([[1, 2, 3, 4], [5, 6, 7, 8]])
  plan(memories, 30_000, Groups, 2, [])
  |> list.length
  |> should.equal(2)
}

pub fn an_oversized_memory_is_rewritten_alone_once_test() -> Nil {
  let huge = Memory(1, 11, 40_000, False)
  plan([huge, ..written([2, 3])], 1, Groups, 4, [])
  |> ids
  |> should.equal([[1]])
  // Once rewritten alone it waits for a group like any other memory.
  let rewritten = Memory(1, 12, 13_000, True)
  plan([rewritten, ..written([2, 3, 4])], 1, Groups, 4, [])
  |> ids
  |> should.equal([[2, 3]])
}

pub fn without_a_group_pairs_of_one_level_come_before_any_pair_test() -> Nil {
  let memories = [Memory(1, 2, 8000, False), ..written([2, 3, 4])]
  plan(memories, 1, Groups, 4, [])
  |> ids
  |> should.equal([[2, 3]])
  plan([Memory(1, 2, 8000, False), Memory(2, 1, 6000, False)], 1, Groups, 4, [])
  |> ids
  |> should.equal([[1, 2]])
}

pub fn a_failed_group_falls_back_to_pairs_and_a_failed_pair_ends_test() -> Nil {
  let memories = written([1, 2, 3, 4])
  plan(memories, 1, Pairs, 4, [])
  |> ids
  |> should.equal([[1, 2]])
  plan(memories, 1, Done, 4, []) |> should.equal([])
  // A batch that already failed is passed over, not retried.
  plan(memories, 1, Pairs, 4, [[1, 2]])
  |> ids
  |> should.equal([[2, 3]])
}

pub fn a_merge_writes_half_its_batch_up_to_the_cap_test() -> Nil {
  consolidation.target(12_000, cap) |> should.equal(6000)
  consolidation.target(40_000, cap) |> should.equal(cap)
  // The aim a pass cannot reach does not push a merge below half: two of
  // four groups fit the width, and a later pass or compaction frees the rest.
  consolidation.plan(
    written([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]),
    40_000,
    24_000,
    cap,
    Groups,
    2,
    [],
    [],
  )
  |> targets
  |> should.equal([6000, 6000])
}

pub fn consolidation_stops_at_the_budget_not_the_aim_test() -> Nil {
  let memories = written([1, 2, 3, 4])
  consolidation.plan(memories, 12_000, 7200, cap, Groups, 4, [], [])
  |> should.equal([])
  consolidation.plan(memories, 11_999, 7200, cap, Groups, 4, [], [])
  |> targets
  |> should.equal([6000])
}

pub fn a_memory_merged_this_compaction_is_not_merged_again_test() -> Nil {
  // Pass one wrote 20 to 23 from sixteen leaves; pass two leaves them be.
  let merged = list.map([20, 21, 22, 23], fn(id) { Memory(id, 1, 4500, False) })
  consolidation.plan(merged, 10_000, 6000, cap, Groups, 4, [], [20, 21, 22, 23])
  |> should.equal([])
  // Not even alone when it is oversized, nor in a batch with older memories.
  let huge = Memory(20, 1, 12_000, False)
  consolidation.plan(
    [huge, ..written([1, 2, 3, 4, 5])],
    6000,
    3600,
    cap,
    Groups,
    4,
    [],
    [20],
  )
  |> ids
  |> should.equal([[1, 2, 3, 4]])
}

pub fn the_newest_memory_merges_only_when_nothing_older_can_test() -> Nil {
  // The newest four leaves are the only group, but two older memories of one
  // level can pair, so the leaves stay as they were written, even though
  // the pair leaves the memories over the budget.
  let older = [Memory(1, 1, 2000, False), Memory(2, 1, 2000, False)]
  let memories = list.append(older, written([3, 4, 5, 6]))
  consolidation.plan(memories, 10_000, 6000, cap, Groups, 4, [], [])
  |> ids
  |> should.equal([[1, 2]])
  // Once this compaction has merged, a batch holding the newest memory
  // waits for the next one, even over the budget.
  consolidation.plan(
    [Memory(9, 1, 6000, False), ..written([3, 4, 5, 6])],
    10_000,
    6000,
    cap,
    Groups,
    4,
    [],
    [9],
  )
  |> should.equal([])
}

pub fn a_merge_fits_the_budget_when_nothing_else_can_test() -> Nil {
  // tansy: memoryTokens 4000 aims at 2400. The four memories are the newest
  // group and nothing older can merge, so they merge. Half of them would
  // leave 6000 and nothing else can merge, so the merge asks for what fits.
  consolidation.plan(written([1, 2, 3, 4]), 4000, 2400, cap, Groups, 4, [], [])
  |> should.equal([Merge(written([1, 2, 3, 4]), 4000)])
  // Two newer memories start the next group; they stay as written and count
  // as saving nothing.
  let newer = [Memory(5, 0, 300, False), Memory(6, 0, 300, False)]
  consolidation.plan(
    list.append(written([1, 2, 3, 4]), newer),
    4000,
    2400,
    cap,
    Groups,
    4,
    [],
    [],
  )
  |> should.equal([Merge(written([1, 2, 3, 4]), 3400)])
  // Merges side by side share what the budget leaves by size.
  consolidation.plan(
    written([1, 2, 3, 4, 5, 6, 7, 8, 9]),
    10_000,
    6000,
    cap,
    Groups,
    4,
    [],
    [],
  )
  |> targets
  |> should.equal([3500, 3500])
  // Never under a quarter of the batch, even when a memory merged earlier in
  // this compaction leaves the group no room at all.
  let small = list.map([1, 2, 3, 4], fn(id) { Memory(id, 0, 1000, False) })
  consolidation.plan(
    [
      Memory(20, 1, 3000, False),
      ..list.append(small, [Memory(5, 0, 1000, False)])
    ],
    3000,
    1800,
    cap,
    Groups,
    4,
    [],
    [20],
  )
  |> should.equal([Merge(small, 1000)])
}

pub fn a_merged_memory_over_the_budget_is_rewritten_alone_test() -> Nil {
  // A merge written before targets followed the budget, alone on the
  // frontier: no pair is left, so it is rewritten alone, to half.
  let merged = Memory(9, 1, 6000, False)
  consolidation.plan([merged], 4000, 2400, cap, Groups, 4, [], [])
  |> should.equal([Merge([merged], 3000)])
  let rewritten = Memory(9, 2, 5000, True)
  consolidation.plan([rewritten], 4000, 2400, cap, Groups, 4, [], [])
  |> should.equal([])
}
