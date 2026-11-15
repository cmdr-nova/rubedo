//// The verdict on a kernel that stops answering decides whether it is ended
//// at once or left to its deadline, from two CPU samples of its process. E2E
//// shows each verdict once; the boundary between them, the samples the
//// process reader cannot give, and ps's time formats are checked here.

import albedo/harness/kernel/process_probe.{Halted, Live, Unsampled, Vanished}
import albedo/harness/kernel/wedge
import gleam/option.{None, Some}
import gleeunit/should

pub fn a_process_using_no_cpu_across_the_window_is_asleep_test() -> Nil {
  // 10 s without an answer, 40 ms of CPU: a C call blocking with the GIL.
  wedge.classify(False, Live(Some(1040)), Some(#(0, 1000)), 10_000)
  |> should.equal(wedge.Asleep)
  // Exactly a twentieth of the window on the CPU is already spinning.
  wedge.classify(False, Live(Some(1500)), Some(#(0, 1000)), 10_000)
  |> should.equal(wedge.Spinning)
  wedge.classify(False, Live(Some(1499)), Some(#(0, 1000)), 10_000)
  |> should.equal(wedge.Asleep)
}

pub fn a_process_computing_with_the_gil_held_is_spinning_test() -> Nil {
  wedge.classify(False, Live(Some(10_900)), Some(#(0, 1000)), 10_000)
  |> should.equal(wedge.Spinning)
}

pub fn a_stopped_or_gone_process_is_said_so_whatever_its_cpu_test() -> Nil {
  wedge.classify(False, Halted(Some(10_900)), Some(#(0, 1000)), 10_000)
  |> should.equal(wedge.Stopped)
  wedge.classify(False, Vanished, None, 10_000)
  |> should.equal(wedge.Gone)
}

pub fn a_remote_or_unreadable_process_is_only_unresponsive_test() -> Nil {
  // A remote kernel's pid is another machine's: no verdict ends it early.
  wedge.classify(True, Live(Some(1000)), Some(#(0, 1000)), 10_000)
  |> should.equal(wedge.Unresponsive)
  wedge.classify(False, Unsampled, None, 10_000)
  |> should.equal(wedge.Unresponsive)
  wedge.classify(False, Live(None), None, 10_000)
  |> should.equal(wedge.Unresponsive)
  // No window yet: the first sample is this one.
  wedge.classify(False, Live(Some(1000)), Some(#(10_000, 1000)), 10_000)
  |> should.equal(wedge.Unresponsive)
}

pub fn the_cpu_window_opens_at_the_first_miss_with_a_cpu_time_test() -> Nil {
  wedge.window(None, Live(None), 5) |> should.equal(None)
  wedge.window(None, Halted(Some(70)), 5) |> should.equal(Some(#(5, 70)))
  wedge.window(Some(#(5, 70)), Live(Some(90)), 9)
  |> should.equal(Some(#(5, 70)))
}

pub fn ps_cpu_times_are_read_in_every_format_it_prints_test() -> Nil {
  process_probe.cpu_ms("0:00.05") |> should.equal(Some(50))
  process_probe.cpu_ms("0:01.23") |> should.equal(Some(1230))
  process_probe.cpu_ms("12:34.56") |> should.equal(Some(754_560))
  process_probe.cpu_ms("1:02:03.45") |> should.equal(Some(3_723_450))
  process_probe.cpu_ms("00:00:07") |> should.equal(Some(7000))
  process_probe.cpu_ms("soon") |> should.equal(None)
}
