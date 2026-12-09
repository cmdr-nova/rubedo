//// How often a persistent-agent memory is rewritten over a long life, under
//// the level-based consolidation and under the scheme it replaced. Each
//// fold publishes `per_fold` written memories of `memory` estimated tokens,
//// then consolidation runs as the extension runs it, with every merge
//// writing exactly its target. Run with
//// `gleam run -m albedo/manual/consolidation_rewrites`.

import albedo_ext_persistent_agent/consolidation
import albedo_model/size
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/result

const memories = 200

const memory = 3000

const budget = 60_000

const cap = 8000

const passes = 8

type Node {
  Node(id: Int, level: Int, tokens: Int, leaves: List(Int))
}

type Life {
  Life(
    frontier: List(Node),
    next: Int,
    rewrites: Dict(Int, Int),
    merges: Int,
    written: Int,
  )
}

pub fn main() -> Nil {
  list.each([1, 4, 10], fn(per_fold) {
    report("levels", per_fold, live(per_fold, by_level))
    report("oldest", per_fold, live(per_fold, by_age))
  })
}

fn report(scheme: String, per_fold: Int, life: Life) -> Nil {
  let total = dict.fold(life.rewrites, 0, fn(sum, _, count) { sum + count })
  let held = list.fold(life.frontier, 0, fn(sum, node) { sum + node.tokens })
  io.println(
    scheme
    <> " per_fold="
    <> int.to_string(per_fold)
    <> " rewrites/memory="
    <> float_text(total * 100 / memories)
    <> " max_rewrites="
    <> int.to_string(
      dict.fold(life.rewrites, 0, fn(top, _, count) { int.max(top, count) }),
    )
    <> " merges="
    <> int.to_string(life.merges)
    <> " merge_output_tokens="
    <> int.to_string(life.written)
    <> " frontier="
    <> int.to_string(list.length(life.frontier))
    <> " held="
    <> int.to_string(held)
    <> " max_level="
    <> int.to_string(
      list.fold(life.frontier, 0, fn(top, node) { int.max(top, node.level) }),
    ),
  )
}

fn float_text(hundredths: Int) -> String {
  int.to_string(hundredths / 100)
  <> "."
  <> string_pad(int.to_string(hundredths % 100))
}

fn string_pad(digits: String) -> String {
  case digits {
    "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" -> "0" <> digits
    _ -> digits
  }
}

fn live(per_fold: Int, consolidate: fn(Life) -> Life) -> Life {
  let life = Life([], 0, dict.new(), 0, 0)
  upto(memories / per_fold)
  |> list.fold(life, fn(life, _) {
    let written =
      upto(per_fold)
      |> list.map(fn(offset) {
        Node(life.next + offset, 0, memory, [life.next + offset])
      })
    Life(
      ..life,
      frontier: list.append(life.frontier, written),
      next: life.next + per_fold,
    )
    |> consolidate
  })
}

/// 0 up to `n`, not including it.
fn upto(n: Int) -> List(Int) {
  case n <= 0 {
    True -> []
    False -> list.append(upto(n - 1), [n - 1])
  }
}

fn held(life: Life) -> Int {
  list.fold(life.frontier, 0, fn(sum, node) { sum + node.tokens })
}

/// The new scheme: `consolidation.plan`, pass after pass.
/// One pass of merges per compaction, as the extension makes.
fn by_level(life: Life) -> Life {
  level_passes(life, 1, [])
}

/// Passes of one compaction; `written` are the memories its merges wrote.
fn level_passes(life: Life, left: Int, written: List(Int)) -> Life {
  let aim = budget * 6 / 10
  let count = batch_counter(life)
  let measured = fn(tokens) { size.Total(tokens, False, 0, option.None) }
  let sized =
    list.map(life.frontier, fn(node) {
      consolidation.Memory(node.id, node.level)
    })
  let counted =
    consolidation.Sized(measured(held(life)), fn(batch) {
      Ok(measured(count(batch)))
    })
  case left == 0 {
    True -> life
    False ->
      case
        consolidation.plan(
          sized,
          counted,
          budget,
          aim,
          cap,
          consolidation.Groups,
          4,
          [],
          written,
        )
      {
        Ok([]) | Error(Nil) -> life
        Ok(merges) -> {
          let merged =
            list.fold(merges, life, fn(life, planned) {
              let ids = list.map(planned.batch, fn(memory) { memory.id })
              merge(life, ids, length(count(planned.batch), planned.length))
            })
          let fresh =
            list.map(upto(merged.next - life.next), fn(n) { life.next + n })
          level_passes(merged, left - 1, list.append(written, fresh))
        }
      }
  }
}

fn batch_counter(life: Life) -> fn(List(consolidation.Memory)) -> Int {
  let sizes =
    dict.from_list(
      list.map(life.frontier, fn(node) { #(node.id, node.tokens) }),
    )
  fn(batch: List(consolidation.Memory)) -> Int {
    list.fold(batch, 0, fn(total, memory) {
      total + { dict.get(sizes, memory.id) |> result.unwrap(0) }
    })
  }
}

/// What a merge of `tokens` writes when it writes exactly what it is asked.
fn length(tokens: Int, asked: consolidation.Length) -> Int {
  case asked {
    consolidation.Half -> tokens / 2
    consolidation.Third -> tokens / 3
    consolidation.Quarter -> tokens / 4
  }
}

/// The scheme it replaced: the oldest memories covering the excess, two at
/// least, while they take more than the budget. Its merges had no target;
/// on Claude they ran to the summarizer's output limit, about 7500 visible
/// tokens, so each writes half its batch up to that.
fn by_age(life: Life) -> Life {
  by_age_passes(life, passes)
}

fn by_age_passes(life: Life, left: Int) -> Life {
  let held = held(life)
  case held <= budget || left == 0 {
    True -> life
    False -> {
      let batch = oldest(life.frontier, held - budget * 6 / 10, 0, [])
      let size = list.fold(batch, 0, fn(sum, node) { sum + node.tokens })
      case batch {
        [_, _, ..] ->
          merge(
            life,
            list.map(batch, fn(node) { node.id }),
            int.min(size / 2, 7500),
          )
          |> by_age_passes(left - 1)
        _ -> life
      }
    }
  }
}

fn oldest(
  nodes: List(Node),
  excess: Int,
  covered: Int,
  taken: List(Node),
) -> List(Node) {
  case nodes, taken {
    [], _ -> list.reverse(taken)
    _, [_, _, ..] if covered >= excess -> list.reverse(taken)
    [node, ..rest], _ ->
      oldest(rest, excess, covered + node.tokens, [node, ..taken])
  }
}

/// Replaces the frontier nodes `ids` with one of `tokens`, counting a
/// rewrite for every written memory they hold.
fn merge(life: Life, ids: List(Int), tokens: Int) -> Life {
  let #(joined, kept) =
    list.partition(life.frontier, fn(node) { list.contains(ids, node.id) })
  let leaves = list.flat_map(joined, fn(node) { node.leaves })
  let level =
    1 + list.fold(joined, 0, fn(top, node) { int.max(top, node.level) })
  let parent = Node(life.next, level, tokens, leaves)
  let frontier = insert(kept, joined, parent)
  Life(
    frontier:,
    next: life.next + 1,
    rewrites: list.fold(leaves, life.rewrites, fn(counts, leaf) {
      dict.upsert(counts, leaf, fn(count) {
        case count {
          option.Some(n) -> n + 1
          option.None -> 1
        }
      })
    }),
    merges: life.merges + 1,
    written: life.written + tokens,
  )
}

/// `kept` with `parent` where `joined` were, the frontier staying in order.
fn insert(kept: List(Node), joined: List(Node), parent: Node) -> List(Node) {
  let first = case joined {
    [node, ..] -> first_leaf(node)
    [] -> 0
  }
  let #(before, after) =
    list.split_while(kept, fn(node) { first_leaf(node) < first })
  list.flatten([before, [parent], after])
}

fn first_leaf(node: Node) -> Int {
  case node.leaves {
    [leaf, ..] -> leaf
    [] -> 0
  }
}
