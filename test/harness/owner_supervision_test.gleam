//// A kernel or its owner going away must still end every process the kernel
//// started, races beyond normal E2E teardown. Split from supervision_test so
//// the two run side by side.

import albedo/daemon/core_store
import albedo/harness/kernel as python
import albedo/harness/sdk/store
import gleam/erlang/process
import gleam/int
import gleeunit/should
import harness/kernel_fixture

/// Cells may not spawn processes themselves, but a library they call may:
/// this defines one, `spawn`, compiled outside any cell.
const library_spawn =
  "library = {}\nexec(compile('import subprocess\\ndef spawn(*args, **kwargs):\\n    return subprocess.Popen(*args, **kwargs)', 'fixture_library.py', 'exec'), library)\nspawn = library['spawn']\n"

pub fn owner_death_still_ends_reported_job_groups_test() -> Nil {
  let assert Ok(store) = store.start(":memory:", "", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(started) =
    python.execute(
      kernel,
      "a",
      "late = run('sleep', '30', timeout=300)\nimport asyncio\nwhile late.group is None:\n    await asyncio.sleep(0.05)\nlate.group.pgid",
      30_000,
    )
  let assert Ok(pgid) = int.parse(started.value)
  // Kill the kernel from inside a cell: no cleanup callback can run, so the
  // supervisor's own record of the job group is the only remaining owner.
  let assert Error(python.Lost) =
    python.execute(
      kernel,
      "b",
      "import os, signal\nos.kill(os.getpid(), signal.SIGKILL)",
      30_000,
    )
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) =
    python.execute(
      probe,
      "c",
      "import os\nstate = 'alive'\ntry:\n    os.killpg("
        <> int.to_string(pgid)
        <> ", 0)\nexcept ProcessLookupError:\n    state = 'gone'\nstate",
      30_000,
    )
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  store.close(store)
}

pub fn kernel_death_ends_unregistered_children_in_its_own_group_test() -> Nil {
  let assert Ok(store) = store.start(":memory:", "", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(started) =
    python.execute(kernel, "start", library_spawn <> "import subprocess
child = spawn(['sleep', '30'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
child.pid", 30_000)
  let assert Ok(pid) = int.parse(started.value)
  let assert Error(python.Lost) =
    python.execute(
      kernel,
      "die",
      "import os, signal
os.kill(os.getpid(), signal.SIGKILL)",
      30_000,
    )
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) = python.execute(probe, "check", "import os
state = 'alive'
try:
    os.kill(" <> int.to_string(pid) <> ", 0)
except ProcessLookupError:
    state = 'gone'
state", 30_000)
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  store.close(store)
}

pub fn shutdown_keeps_ownership_of_late_job_registrations_test() -> Nil {
  let assert Ok(store) = store.start(":memory:", "", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(path) =
    python.execute(
      kernel,
      "start",
      library_spawn <> "import albedo_cells as kernel, os, subprocess, tempfile
from pathlib import Path
fd, report = tempfile.mkstemp(prefix='albedo-owned-shutdown-')
os.close(fd)
def late():
    child = spawn(['sleep', '30'], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    Path(report).write_text(str(child.pid))
    kernel.send({'type': 'job_start', 'id': 'late-fixture', 'pgid': child.pid})
    os._exit(0)
kernel.CLEANUP.append(late)
report",
      30_000,
    )
  let assert Ok(_) = python.stop(kernel)
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) = python.execute(probe, "check", "import os
from pathlib import Path
report = Path(" <> path.value <> ")
pid = int(report.read_text())
report.unlink()
state = 'alive'
try:
    os.kill(pid, 0)
except ProcessLookupError:
    state = 'gone'
state", 30_000)
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  store.close(store)
}

pub fn owner_loss_terminates_a_kernel_held_in_native_code_test() -> Nil {
  let assert Ok(store) = store.start(":memory:", "", core_store.tables())
  // Leaving this block closes the owning store, the owner loss under test,
  // once the cell is inside native code. A failed step still closes it.
  let #(pid, reply) = {
    use <- with_cleanup(fn() { store.close(store) })
    use marker <- with_marker
    let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
    let assert Ok(started) =
      python.execute(
        kernel,
        "pid",
        "import os
os.getpid()",
        30_000,
      )
    let assert Ok(pid) = int.parse(started.value)
    let reply = process.new_subject()
    let _ =
      process.spawn_unlinked(fn() {
        process.send(reply, python.execute(kernel, "native", "import ctypes
from pathlib import Path
native_sleep = ctypes.PyDLL(None).sleep
Path('" <> marker <> "').write_text('entered')
native_sleep(30)", 60_000))
      })
    await_marker(marker, 30_000) |> should.be_true
    #(pid, reply)
  }
  process.receive(reply, 30_000) |> should.equal(Ok(Error(python.Lost)))
  let assert Ok(other) = store.start(":memory:", "", core_store.tables())
  use <- with_cleanup(fn() { store.close(other) })
  let assert Ok(probe) = kernel_fixture.local(other, "/tmp")
  let assert Ok(checked) = python.execute(probe, "check", "import os
state = 'alive'
try:
    os.kill(" <> int.to_string(pid) <> ", 0)
except ProcessLookupError:
    state = 'gone'
state", 30_000)
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  Nil
}

/// The owner's loss still asks an idle kernel to shut down, so its cleanup
/// callbacks run instead of a signal ending it after the shutdown grace.
pub fn owner_loss_runs_the_kernels_cleanup_callbacks_test() -> Nil {
  let assert Ok(store) = store.start(":memory:", "", core_store.tables())
  use marker <- with_marker
  {
    use <- with_cleanup(fn() { store.close(store) })
    let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
    let assert Ok(_) =
      python.execute(kernel, "register", "import albedo_cells as kernel
from pathlib import Path
kernel.CLEANUP.append(lambda: Path('" <> marker <> "').write_text('entered'))", 30_000)
    Nil
  }
  await_marker(marker, 10_000) |> should.be_true
}

// Cleanup must run even when readiness or an assertion fails.
@external(erlang, "owner_supervision_test_support", "with_cleanup")
fn with_cleanup(cleanup: fn() -> Nil, body: fn() -> a) -> a

@external(erlang, "owner_supervision_test_support", "with_marker")
fn with_marker(body: fn(String) -> a) -> a

@external(erlang, "owner_supervision_test_support", "await_marker")
fn await_marker(path: String, timeout_ms: Int) -> Bool
