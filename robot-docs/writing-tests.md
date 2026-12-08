# Write tests

This page defines the project's test policy. It specifies which tests to write,
keep, or delete, and how to check that each test earns its place.
[Test execution](testing.md) covers how the suites run, including tiers by
location, property seeds and budgets, contracts, discovery runs, and gate
limits.

Keep a test only when it fails for a plausible defect in required behavior and
no cheaper test already fails for that defect. Every test costs gate time,
memory, and an edit on each refactor. Skip a test whose maintenance cost exceeds
the failures it is likely to catch, and note in the change which significant
behavior you left untested.

## Pick the cheapest tier that can see the defect

Test through the narrowest interface that exposes the failure:

1. **Pure logic.** Codecs, parsers, line and offset arithmetic, budgets,
   ordering, deduplication, and data migrations. Test the public function in its
   own package.
2. **State machines in process.** Session admission, turns, kernel jobs,
   compaction, history edits, and transfer. Write the interaction as a list of
   operations, replay that sequence against the owner and against a simple
   model, and compare after each step. Inject the clock, the provider, and
   failures.
3. **Contracts across a language or wire boundary.** Values between Gleam and
   Python, SSE, ACP, and the HTTP API. Generate many values, pass the whole
   batch through each side once, and compare. Start each process once per batch,
   not once per case. See
   [cross-language contracts](testing.md#cross-language-contracts).
4. **The real daemon end to end** ([e2e](../e2e/README.md)). Wiring that exists
   only in the assembled system. The next section decides whether a test belongs
   here, and the answer is usually no.

When an owner cannot be tested in tier 1 or 2 because it reads the clock, the
network, or a process directly, inject that dependency instead. Do not write an
end-to-end scenario for each case.

## Write an end-to-end scenario only as a last resort

An end-to-end scenario boots a real daemon, waits on real processes, and breaks
on any refactor along its path. When it fails, its log rarely names the defect.
The suite once held hundreds of scenarios that enumerated logic a unit test
could reach. Do not let it grow back.

Add a scenario only when all three of these conditions hold:

1. **The defect exists only in the assembled system.** It must sit on one of
   these integration points:
   - The daemon process boots, stops, restarts, crashes, or upgrades on a real
     home, and state must survive the real process exit.
   - The daemon spawns and owns a real child process, such as the Python kernel,
     an MCP stdio server, `ssh`, a PTY, or a helper. The defect must be in that
     process's lifecycle (start, survive, reap), not in the messages it
     exchanges.
   - A real client talks to the real listener: the CLI, the ACP adapter, or the
     event socket, including authentication and origin checks on the assembled
     router.
   - A session moves between two daemons, or between this build and the
     [reference build](testing.md#mixed-version-moves).
   - The daemon discovers and loads installed extensions and their kernel
     bindings.
2. **No lower tier can observe it**, even after you inject the clock, the
   provider, the filesystem, or a process. When the only obstacle is a missing
   seam, add the seam and test in process.
3. **No existing scenario already crosses the same integration point.** Add an
   assertion to that scenario instead of adding a file or a test method.

These cases never justify a scenario, whatever the code path:

| Behavior                                                               | Test it with                                                                                                                                      |
| ---------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| An HTTP route's statuses, validation, error codes, and bodies          | Handler tests in `apps/albedo/test/albedo/http`, the [`openapi_encodings` contract](testing.md#openapi_encodings), and Go `testwire` exchanges    |
| A provider's wire format, streaming, retries, sign-in, or catalog      | The adapter's package or extension tests with scripted frames, as in `antigravity_upstream_test`                                                  |
| Turn, model loop, compaction, history, rewind, queue, or hook verdicts | [`turn_harness`](../apps/albedo/test/albedo/support/turn_harness.gleam), which runs the real runtime, session, and store with a scripted provider |
| Tables, migrations, deletion, and the rows a transfer carries          | Store fixtures and `transfer_pair` in `apps/albedo/test/albedo`                                                                                   |
| A kernel binding's or plugin's Python logic                            | `test/harness`, which can run a real kernel over stdio                                                                                            |
| TUI, CLI, and web client behavior                                      | Go unit tests against [`testwire.NewDaemon`](testing.md#fake-daemons-in-go), the TUI shot gallery, and `web/scripts` tests                        |
| An extension's tools, routes, hooks, storage, and transfer adapter     | The extension's own package tests in `extensions/<name>/test`                                                                                     |
| Prompt text, notices, labels, and other wording                        | Nothing; see [delete, or don't write](#delete-or-dont-write)                                                                                      |

When a scenario does qualify, follow these rules:

- Keep one scenario per integration point or user journey. Cover several
  postconditions in that one scenario rather than splitting them into methods
  that each boot the same path.
- Name the integration point and the defect class in the module docstring, and
  say why no lower tier can see it.
- When the integration point takes varied input, such as request framing,
  handshake headers, byte ranges, reconnect sequences, or crash points, write
  the scenario as a property against one daemon for the whole run. Push the bulk
  of the cases down to a pure function where one exists, and keep the end-to-end
  property for the wiring. Keep the gate budget to a few seconds;
  [discovery runs](testing.md#discovery-runs) supply the long budget.
- Put a scenario owned by one extension beside it, in
  `extensions/<name>/e2e/<name>_test.py`. Put core scenarios in `e2e/`, and Go
  client scenarios that launch, stop, or install real daemon processes in
  `cli/test/e2e`. Scenario basenames are unique across these places.
- When a scenario fails for a defect a lower tier could have caught, add that
  lower-tier test as the regression. Do not add another scenario.

A reviewer should refuse a new scenario that does not name its integration
point, or that a row of the table above covers.

## Use the property frameworks

Write a test of logic that takes a range of inputs as a property or model test.
That rule covers pure functions, codecs, parsers, budgets, state machines, and
wire contracts. Use the project's framework for the language through its
wrapper:

| Language | Library    | Call it through                                                                |
| -------- | ---------- | ------------------------------------------------------------------------------ |
| Gleam    | qcheck     | [`albedo_property.run`](../packages/albedo_property/src/albedo_property.gleam) |
| Go       | rapid      | [`property.Check`](../cli/internal/property/property.go)                       |
| Python   | Hypothesis | [`hypothesis_profiles`](../test/hypothesis_profiles.py)                        |
| Web      | fast-check | `check` from [property.mjs](../web/scripts/property.mjs)                       |
| Rust     | proptest   | [`property::config`](../native/render/src/property.rs)                         |

Write a hand-picked example only in these cases:

- It is a named regression for a shrunk counterexample or a fixed bug.
- The contract fixes one specific output, such as a documented error for one
  input.
- It is an end-to-end scenario through the real daemon.

When you change an area whose tests are lists of examples, replace them with a
property and keep the regressions among them as named examples.

Do not call a library directly, and do not add another property library. The
wrappers apply the gate's fixed seed and budget, the discovery overrides, and
the rule that no failure store enters the tree. A direct call runs with a random
seed in the gate, so you cannot replay its CI failure from the log.
[test/property_wrappers.py](../test/property_wrappers.py) refuses a direct call
or another library, and [test/quick.sh](../test/quick.sh) runs it. See
[seeds and budgets](testing.md#seeds-and-budgets) for each wrapper's API.

## Choose the oracle

Derive expected results from the documented contract or from examples worked out
by hand. Never copy the implementation's logic into an assertion or a model.

- **Example.** Use an example only as the property frameworks section allows. A
  regression test must fail on the original defect and pass with the fix. Verify
  both before committing it.
- **Property.** State a rule that holds for every input. For example, encode
  then decode returns the original value, normalizing twice equals normalizing
  once, input order does not change the result, or an invariant survives every
  operation.
- **Reference model.** Compare against a model too simple to share the bug, such
  as a list for an index, a full recomputation for an incremental summary, a
  linear scan for a query, or an exhaustive search over small instances for a
  planner.
- **Operation sequences.** For caches, queues, lifecycles, and other state
  machines, replay generated histories against a model such as a map. Those
  sequences catch ordering and interleaving bugs that single-operation examples
  miss.
- **Conformance suite.** When provider adapters, storage backends, or a fake and
  the real implementation must agree, run one parametrized suite against all of
  them. Prefer a fake checked by that suite over a mock. The test harness checks
  Go fake daemons against the OpenAPI document this way. See
  [fake daemons in Go](testing.md#fake-daemons-in-go).
- **Compatibility fixtures.** Commit payloads and databases written by old
  versions and verify that current code reads them. Record them on a build from
  before the change, never with current code, because recording with current
  code only tests the code against itself. See
  [storage migrations](migrations.md).

Assert what the contract requires. Check exact strings, structure, or call order
only when the contract fixes them, and check error kinds or codes rather than
messages. After an error, check the postconditions as well. Verify that state is
unchanged, no partial write occurred, and retries remain idempotent where
promised. Use a snapshot only when the captured output is itself the behavior.

## Write generated tests that find bugs

Follow these practices when writing property and model tests:

- Make operands interact. Use small key and value domains so overwrites,
  duplicates, and reuse happen. Mix existing, missing, removed, and fresh IDs.
  Favor empty, single, duplicate, unsorted, maximum-size, and multibyte inputs.
- Vary how a state is reached, not only what it contains. Vary when reads
  happen, because a read can fill a cache or force deferred work and hide a bug.
- Build valid structures, then break one constraint at a time. Fuzz every parser
  and decoder that accepts untrusted input with unconstrained input as well, and
  assert that it neither crashes nor hangs.
- Inspect what the generator produces. Count the interesting events, such as
  overwrites, cache hits after a change, and rejected inputs. More cases do not
  fix a generator that rarely builds the target interaction. Enforce event
  counts only at the gate's seed, as
  [seeds and budgets](testing.md#seeds-and-budgets) describes.
- Keep the gate deterministic by using a fixed seed, a small budget, and a
  replay of every saved counterexample. Print the seed on failure so the log
  alone reproduces it. Run fresh seeds and long budgets with
  [discovery runs](testing.md#discovery-runs), outside the gate.
- Commit each shrunk counterexample as a named example regression, because a
  later generator change may stop producing it. See
  [counterexamples](testing.md#counterexamples).

Large exploratory suites belong on a discovery branch, not on `main`. That rule
covers unoptimized models, operation grammars, and fault schedules meant to run
for hours. Each confirmed bug leaves that branch as one change containing a
deterministic regression test in the cheapest tier and the smallest complete
fix.

## Check that a test can fail

Plant a plausible defect for each test you add or keep, such as a skipped
invalidation, a dropped overwrite, or a removed guard. Confirm the test fails,
then revert the defect. A test that still passes is blind. Fix it or delete it.

When a new test replaces old ones, plant the defects the old tests guarded and
confirm that the new test fails for each before deleting them. Name the defects
the remaining tests cover in the commit message.

## Fix what the tests find

A failure that shows the product breaking its contract is a bug, not a test
problem. Fix the product in the owning module, keep the failing case as a named
regression, and update the canonical page when the fix changes documented
behavior. When the contract is ambiguous, choose the behavior a caller would
expect, document it, and test it.

Do not weaken an assertion, raise a budget, or add a retry to make a real
failure pass.

## Wait on events, not time

A test that waits on real time fails when the machine is busy. CI runs many
suites side by side, so a wait that fits an idle laptop can miss there.

- Wait for the event itself, such as a log line, a row, a status, or a message.
  Do not sleep and then check.
- Give a wait for an expected event a deadline of at least 10 seconds. The
  deadline only bounds a hang, and a passing run returns as soon as the event
  arrives.
- Keep a check that something does not happen short. Its wait is the test's cost
  on every run, and a busy machine only makes it more lenient.
- When the deadline itself is the behavior under test, inject the clock or scale
  the timer, and keep the inner and outer waits consistent.
- Before changing a deadline for an intermittent failure, reproduce it under
  load with `python3 test/manual/stress.py <command>` and measure the slow
  operation. Do not hide a race with a longer wait.

## Delete, or don't write

Delete a test, or skip writing it, when any of these conditions hold:

- No plausible defect fails the test, or it only asserts constants, copy,
  defaults, formatting, source text, or record-field forwarding.
- The test restates the implementation, so a refactor breaks it and a bug does
  not.
- The test mocks the unit under test, or mocks more than the external boundary.
- Another test already fails for the same defect. Extend an existing test before
  adding an overlapping one. When a property or model test covers a group of
  example tests, delete the examples and keep the named regressions.
- The test snapshots rendered output with no rule behind it.
- The test sleeps to wait for asynchronous work, or waits on a deadline that is
  not the behavior under test.

To decide on a test whose value is unclear, plant the defect it claims to catch.
Delete the test if nothing fails, or if a cheaper or broader test fails too.
Prune one area per change and run the affected suites. When you delete a test
module, delete the support modules, probes, and fake servers that only it used.

## Conventions

Follow these conventions across the test suites:

- Name the behavior in the test name. Start each module with a docstring that
  names the defect class it catches and explains why a cheaper tier cannot.
  Comment a test only when its reason is not obvious.
- Write tests and test support in Gleam for the daemon. See
  [write Gleam](contributing.md#write-gleam-and-keep-values-typed).
- Keep one area per end-to-end file, named after that area. `./test.sh` selects
  end-to-end files by name, selects an extension's own scenarios for any change
  inside that extension, and selects core scenarios by
  [e2e/areas.toml](../e2e/areas.toml).
- Write Python tests as pytest functions with plain `assert`. Use
  `pytest.mark.parametrize` for independent cases that are cheap to set up, and
  a loop for cases that share an expensive kernel or daemon. Hold setup in
  context managers, `contextlib.ExitStack`, or plain helper classes, never in
  `conftest.py` or fixtures injected by name, so `ty` and the annotation rules
  check every value. Built-in `tmp_path` and `monkeypatch` are fine. Keep state
  in locals or helper objects, not module globals.
- Each end-to-end test opens
  `with Provider(...) as provider, Albedo(provider) as app:`, which boots a
  private daemon from the run's snapshot and discards it afterwards. A test may
  write `config.json`, `extensions.json`, or `creds`, change the environment in
  `prepare`, or restart its daemon without affecting any other. Use
  `app.peer(name)` for a second daemon, and stop a fake server in the same
  `with` block that started it. Never boot a daemon yourself. Read the
  [harness docstring](../e2e/harness.py) for the API.
- Signal only processes the test can show are its own. See
  [resource limits](testing.md#resource-limits).
- Keep live network and credential experiments out of the suite. Those belong in
  `test/manual`.
- Add a new suite to the list in [test.sh](../test.sh) with what it needs
  prepared, and a new static check to its group in
  [test/quick.sh](../test/quick.sh). See [the gate](testing.md#the-gate).
- Run the affected suites and report real results before calling the work done.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Storage migrations](migrations.md)
