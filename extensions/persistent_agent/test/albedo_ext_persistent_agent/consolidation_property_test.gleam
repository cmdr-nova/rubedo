//// The consolidation planner's documented rules, over generated frontiers.
////
//// Defects: a memory merged twice in one pass or in one compaction; a batch
//// that is not a run of four of one level or an adjacent pair; a batch that
//// failed already taken again; more merges than the width; a pass started
//// by a size that is only a provisional estimate, or under the budget; the
//// newest group of written memories merged while older ones remain; a failed
//// count lost instead of failing the plan. The examples in
//// consolidation_test keep the choice and length cases worked by hand.

import albedo_ext_persistent_agent/consolidation.{
  type Memory, Done, Groups, Memory, Pairs, Sized,
}
import albedo_model/size
import albedo_property
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import qcheck.{type Generator}

type Case {
  Case(
    frontier: List(#(Memory, Int)),
    budget: Int,
    aim: Int,
    width: Int,
    sizes: consolidation.Sizes,
    failed: List(List(Int)),
    written: List(Int),
    provisional: Bool,
  )
}

fn frontier() -> Generator(List(#(Memory, Int))) {
  let entry =
    qcheck.tuple2(
      qcheck.from_weighted_generators(#(4, qcheck.return(0)), [
        #(2, qcheck.return(1)),
        #(1, qcheck.return(2)),
      ]),
      qcheck.bounded_int(500, 6000),
    )
  use entries <- qcheck.map(qcheck.generic_list(
    entry,
    qcheck.bounded_int(0, 14),
  ))
  list.index_map(entries, fn(entry, index) {
    #(Memory(index + 1, entry.0), entry.1)
  })
}

fn case_() -> Generator(Case) {
  use frontier <- qcheck.bind(frontier())
  let held = list.fold(frontier, 0, fn(total, entry) { total + entry.1 })
  let ids = list.map(frontier, fn(entry) { { entry.0 }.id })
  let some_ids =
    qcheck.generic_list(
      qcheck.bounded_int(1, int.max(1, list.length(ids))),
      qcheck.bounded_int(0, 3),
    )
  let consecutive = {
    use start, size <- qcheck.map2(
      qcheck.bounded_int(1, int.max(1, list.length(ids))),
      qcheck.from_generators(qcheck.return(2), [qcheck.return(4)]),
    )
    list.filter(ids, fn(id) { id >= start && id < start + size })
  }
  use #(budget, aim_cut, width), #(sizes, failed, written, provisional) <- qcheck.map2(
    qcheck.tuple3(
      qcheck.bounded_int(int.max(1, held / 3), int.max(1, held + 2000)),
      qcheck.bounded_int(0, 3000),
      qcheck.bounded_int(1, 4),
    ),
    qcheck.tuple4(
      qcheck.from_weighted_generators(#(4, qcheck.return(Groups)), [
        #(2, qcheck.return(Pairs)),
        #(1, qcheck.return(Done)),
      ]),
      qcheck.generic_list(consecutive, qcheck.bounded_int(0, 2)),
      qcheck.from_weighted_generators(#(3, qcheck.return([])), [
        #(1, some_ids),
      ]),
      qcheck.from_weighted_generators(#(5, qcheck.return(False)), [
        #(1, qcheck.return(True)),
      ]),
    ),
  )
  Case(
    frontier,
    budget,
    int.max(0, budget - aim_cut),
    width,
    sizes,
    failed,
    written,
    provisional,
  )
}

fn measured(tokens: Int) -> size.Total {
  size.Total(tokens, False, 0, None)
}

fn run(
  case_: Case,
  count_fails: Bool,
) -> Result(List(consolidation.Merge), Nil) {
  let tokens =
    dict.from_list(
      list.map(case_.frontier, fn(entry) { #({ entry.0 }.id, entry.1) }),
    )
  let held = list.fold(case_.frontier, 0, fn(total, entry) { total + entry.1 })
  let held = case case_.provisional {
    // The whole size is a guess whose correction has not settled.
    True -> size.Total(0, False, held, Some(size.Provisional(1500, 0)))
    False -> measured(held)
  }
  let of = fn(batch: List(Memory)) {
    case count_fails {
      True -> Error(Nil)
      False ->
        Ok(
          measured(
            list.fold(batch, 0, fn(total, memory) {
              let assert Ok(tokens) = dict.get(tokens, memory.id)
              total + tokens
            }),
          ),
        )
    }
  }
  consolidation.plan(
    list.map(case_.frontier, fn(entry) { entry.0 }),
    Sized(held, of),
    case_.budget,
    case_.aim,
    8000,
    case_.sizes,
    case_.width,
    case_.failed,
    case_.written,
  )
}

fn ids(batch: List(Memory)) -> List(Int) {
  list.map(batch, fn(memory) { memory.id })
}

/// Whether `batch` is consecutive in `frontier`.
fn consecutive(frontier: List(Memory), batch: List(Memory)) -> Bool {
  case batch {
    [] -> False
    [first, ..] ->
      list.drop_while(frontier, fn(memory) { memory != first })
      |> list.take(list.length(batch))
      == batch
  }
}

fn newest_group(frontier: List(Memory)) -> List(Int) {
  let trailing =
    list.reverse(frontier)
    |> list.take_while(fn(memory) { memory.level == 0 })
  // Grouped in fours from the oldest of the trailing written memories, the
  // last group, whole or still forming.
  let count = list.length(trailing)
  let last = case count % 4 {
    0 -> int.min(count, 4)
    rest -> rest
  }
  list.take(trailing, last) |> ids
}

pub fn plans_follow_the_documented_rules_test() -> Nil {
  use case_ <- albedo_property.run(500, case_())
  let frontier = list.map(case_.frontier, fn(entry) { entry.0 })
  let held = list.fold(case_.frontier, 0, fn(total, entry) { total + entry.1 })
  let assert Ok(merges) = run(case_, False)
  let batches = list.map(merges, fn(merge) { merge.batch })
  let taken = list.flat_map(batches, ids)
  // Nothing starts under the budget, from a guess, or once a round is done.
  case held <= case_.budget || case_.provisional || case_.sizes == Done {
    True -> check(merges == [])
    False -> Nil
  }
  assert list.length(merges) <= case_.width
  assert list.unique(taken) == taken
  list.each(batches, fn(batch) { check_batch(case_, frontier, batch) })
  // The newest group merges only when it is all there is and nothing was
  // written this compaction.
  let newest = newest_group(frontier)
  case list.any(taken, list.contains(newest, _)) {
    True -> {
      assert list.length(newest) == list.length(frontier)
      assert case_.written == []
    }
    False -> Nil
  }
  // A failed count fails the plan whenever the plan would count.
  case merges {
    [] -> Nil
    [_, ..] -> check(run(case_, True) == Error(Nil))
  }
}

fn check_batch(
  case_: Case,
  frontier: List(consolidation.Memory),
  batch: List(consolidation.Memory),
) -> Nil {
  assert consecutive(frontier, batch)
  let same_level = list.unique(list.map(batch, fn(m) { m.level }))
  case list.length(batch) {
    4 -> {
      assert case_.sizes == Groups
      assert list.length(same_level) == 1
    }
    2 -> Nil
    _ -> panic as "a batch is neither a run of four nor a pair"
  }
  assert !list.contains(case_.failed, ids(batch))
  assert !list.any(ids(batch), list.contains(case_.written, _))
}

fn check(holds: Bool) -> Nil {
  assert holds
}
