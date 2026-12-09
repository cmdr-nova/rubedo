import albedo_process/atomic
import gleam/erlang/process

pub fn signed_slots_get_put_add_sub_and_cas_test() -> Nil {
  let cells = atomic.new(3)
  assert atomic.get(cells, 1) == 0
  assert atomic.get(cells, 2) == 0
  assert atomic.get(cells, 3) == 0

  atomic.put(cells, 1, -42)
  assert atomic.get(cells, 1) == -42
  assert atomic.get(cells, 2) == 0

  atomic.add(cells, 2, 10)
  atomic.add(cells, 2, 5)
  assert atomic.get(cells, 2) == 15
  assert atomic.sub_get(cells, 2, 20) == -5
  assert atomic.get(cells, 2) == -5

  assert atomic.compare_exchange(cells, 3, 0, 7)
  assert atomic.get(cells, 3) == 7
  assert !atomic.compare_exchange(cells, 3, 0, 9)
  assert atomic.get(cells, 3) == 7
  assert atomic.compare_exchange(cells, 3, 7, 11)
  assert atomic.get(cells, 3) == 11
}

pub fn unsigned_slots_wrap_at_64_bit_boundary_test() -> Nil {
  let unsigned = atomic.new_unsigned(2)
  assert atomic.get(unsigned, 1) == 0
  assert atomic.sub_get(unsigned, 1, 1) == 18_446_744_073_709_551_615

  atomic.put(unsigned, 2, 1)
  assert atomic.compare_exchange(unsigned, 2, 1, 2)
  assert atomic.sub_get(unsigned, 2, 1) == 1
  assert atomic.sub_get(unsigned, 2, 1) == 0
}

pub fn atomic_updates_are_visible_across_processes_test() -> Nil {
  let cells = atomic.new(1)
  let done = process.new_subject()
  process.spawn_unlinked(fn() {
    let swapped = atomic.compare_exchange(cells, 1, 0, 99)
    process.send(done, swapped)
  })
  assert process.receive(done, 5000) == Ok(True)
  assert atomic.get(cells, 1) == 99
}
