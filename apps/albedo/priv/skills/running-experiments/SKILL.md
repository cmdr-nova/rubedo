---
name: running-experiments
description: Plan, run, and interpret measured experiments with reproducible source and evidence. Use when testing a hypothesis, comparing implementations or configurations, running an ablation or benchmark, or iterating toward a measured goal. Not for ordinary implementation and regression testing, or literature-only research.
---

# Running experiments

Keep the question, variant, and run distinct. Repeating a run after an
environment repair is not a new hypothesis. Use existing project tools and
notes.

## Plan the comparison

Before launch, record:

- The question, baseline, proposed difference, and evidence against the
  hypothesis.
- Metric, evaluator revision, inputs or data split, and comparable conditions.
- Correctness constraints, meaningful effect, repetitions or seeds, and
  confirmation rule. Separate exploration from confirmation when selection could
  overfit.
- Authorized compute, time, cost, concurrency, stopping conditions, and a repair
  limit. Ask when missing limits would authorize material spending or prolonged
  work.

Run and inspect the baseline. Record evaluator or data repairs and rerun
affected comparisons. Do not quietly change scoring to favor a variant.

## Preserve execution and evidence

Use an immutable source snapshot or exact commit. Branch names and jj change IDs
can move. Check dirty, untracked, generated, and ignored inputs before launch. A
worktree isolates edits but does not freeze running source. Keep measured
revisions reachable without rewriting them, and leave executed files untouched.

Keep commits and branch changes within authorization. For jj, snapshot before
recording the commit and use `jj new <base-commit-id>` for the next variant.
Choose the measured winner for a dependent follow-up, or the shared baseline for
an independent comparison. Choose source ancestry to suit the comparison.

Give each repetition its own run ID, even with identical code. Record:

```text
question, baseline, intended difference
run ID, source snapshot, evaluator revision
command, relevant environment/config, dependencies, data/split, seed
execution host, machine/resources, exit status, measurements
log/artifact paths, decision, next action or stop reason
```

Record no secrets. Preserve earlier attempts and evidence outside project source
unless the project versions them. A work item can link evidence, not replace it.
`job.save(path)` needs completed, fully retained output and cannot recover
discarded bytes. Plan durable capture before launch for logs that may exceed
retention.

## Run and decide

Bind a `run()` handle with `cwd=` for the intended snapshot and `timeout=`
within the budget. For remote execution, use `remote.connect()` or the project's
launcher. Verify the revision and effective configuration on the execution host.
Record that host, not just where files were edited.

Await the job or let its completion wake the session. Process independent
results as they arrive, but wait for all required evidence before comparing
variants. For authorized parallel work, use `orchestrating-agents` with explicit
file ownership and compute limits.

Inspect logs and confirm the evaluator actually ran, then classify the result:

- **Execution failure.** Diagnose the failure and record another attempt within
  the repair budget.
- **Valid negative.** Preserve the result. Changing the hypothesis creates a new
  variant.
- **Inconclusive.** State the missing evidence and repeat only within budget.
- **Apparent improvement.** Apply the planned confirmation rule before adopting
  it.

The question determines the classification. Running out of memory may be a setup
failure or the answer to whether a workload fits. Preserve ambiguity when
evidence cannot distinguish them. A successful exit alone is not a measurement.

Continue authorized work until you reach the goal, exhaust the budget, hit an
interruption, or meet a real blocker. Do not end by announcing an executable
next step. Act, leave a live job or explicit scheduled wake, or state why work
stopped. Ending a turn schedules nothing.

## Examples and report

For parser equivalence, pin the corpus and comparator. A missing dependency is
an execution failure. A reproducible output mismatch is negative evidence, and
fixing the candidate creates a new variant rather than a retroactive pass.

For index performance, first verify answer equivalence. Control inputs and
warm-up, interleave repetitions to reduce drift, and keep competing workloads
away. `run()` attempts lower process priority, but does not guarantee comparable
scheduling. One faster run needs confirmation under the planned effect
threshold.

Report what ran, measured results and uncertainty, the decision, and next action
or stop reason. Link run records. Do not equate unestablished improvement with
equivalence, or a completed run with a validated result.
