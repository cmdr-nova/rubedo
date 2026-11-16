//// Which memories persistent-agent merges. The rules only show over many
//// folds and levels, and in what a merge is asked to write, which a fake
//// provider run reaches only a few steps of.

import albedo/harness/extensions/persistent_agent/consolidation.{
  Done, Groups, Memory, Pairs,
}
import gleam/list
import gleeunit/should

const cap = 8000

fn written(ids: List(Int)) -> List(consolidation.Memory) {
  list.map(ids, fn(id) { Memory(id, 0, 3000, False) })
}

fn ids(batches: List(List(consolidation.Memory))) -> List(List(Int)) {
  list.map(batches, list.map(_, fn(memory) { memory.id }))
}

fn never(_batch: List(consolidation.Memory)) -> Bool {
  False
}

pub fn the_oldest_run_of_four_of_one_level_merges_test() -> Nil {
  let memories = [Memory(9, 1, 6000, False), ..written([1, 2, 3, 4, 5, 6])]
  consolidation.plan(memories, 1, cap, Groups, 4, never)
  |> ids
  |> should.equal([[1, 2, 3, 4]])
}

pub fn a_pass_takes_runs_until_their_savings_cover_the_need_test() -> Nil {
  let memories = written([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
  // Each run of four saves half its 12000 tokens.
  consolidation.plan(memories, 7000, cap, Groups, 4, never)
  |> ids
  |> should.equal([[1, 2, 3, 4], [5, 6, 7, 8]])
  consolidation.plan(memories, 100_000, cap, Groups, 2, never)
  |> list.length
  |> should.equal(2)
}

pub fn an_oversized_memory_is_rewritten_alone_once_test() -> Nil {
  let huge = Memory(1, 11, 40_000, False)
  consolidation.plan([huge, ..written([2, 3])], 1, cap, Groups, 4, never)
  |> ids
  |> should.equal([[1]])
  // Once rewritten alone it waits for a group like any other memory.
  let rewritten = Memory(1, 12, 13_000, True)
  consolidation.plan([rewritten, ..written([2, 3])], 1, cap, Groups, 4, never)
  |> ids
  |> should.equal([[2, 3]])
}

pub fn without_a_group_pairs_of_one_level_come_before_any_pair_test() -> Nil {
  let memories = [Memory(1, 2, 8000, False), ..written([2, 3])]
  consolidation.plan(memories, 1, cap, Groups, 4, never)
  |> ids
  |> should.equal([[2, 3]])
  consolidation.plan(
    [Memory(1, 2, 8000, False), Memory(2, 1, 6000, False)],
    1,
    cap,
    Groups,
    4,
    never,
  )
  |> ids
  |> should.equal([[1, 2]])
}

pub fn a_failed_group_falls_back_to_pairs_and_a_failed_pair_ends_test() -> Nil {
  let memories = written([1, 2, 3, 4])
  consolidation.plan(memories, 1, cap, Pairs, 4, never)
  |> ids
  |> should.equal([[1, 2]])
  consolidation.plan(memories, 1, cap, Done, 4, never) |> should.equal([])
  // A batch that already failed is passed over, not retried.
  let failed = fn(batch) { ids([batch]) == [[1, 2]] }
  consolidation.plan(memories, 1, cap, Pairs, 4, failed)
  |> ids
  |> should.equal([[2, 3]])
}

pub fn a_merge_writes_half_its_batch_up_to_the_cap_test() -> Nil {
  consolidation.target(12_000, cap) |> should.equal(6000)
  consolidation.target(40_000, cap) |> should.equal(cap)
}
