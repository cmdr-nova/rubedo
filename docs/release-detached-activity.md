# Detached release activity inventory

The authenticated release status now includes runtime and terminal observations
in addition to ingress and registry counts. These observations do not start,
reattach, stop, or kill a kernel. They deliberately cannot certify quiescence.

The actor's runtime inventory includes held kernels, unknown observations, last
published live cells and jobs, busy kernels, reported awaited remote jobs, boot
and preparation queues, active and stopping workers, unresolved stops, deferred
work, spare kernels, and reservation counters. A separate checked ledger read
counts every recorded kernel, including records not attached to this runtime. A
failed read returns an unknown inventory instead of a misleading empty count.

The terminal count observes the existing terminal manager without starting one.
It counts tracked terminal workers, including idle or exited workers that still
have an entry. Missing manager and a failed observation are distinguished.
Neither establishes absence of orphaned external processes.

The controller must block if any kernel remains held or recorded unless a
separate, reviewed reconciliation establishes that its state and every job can
safely survive the update. Unknown observations, queued work, pending cleanup,
and unexplained external processes are blockers. Cached kernel facts and
asynchronous counters are not a stable global barrier.

Some extension jobs use the runtime worker pool or kernel job tracking. Others
run in session actors, arbitrary extension workers, or remote services, and are
not universally registered. The explicit
`extension_job_coverage_complete: false` flag remains until every job producer
participates in a lifetime barrier. This change does not stop or cancel remote
work or turn a failed result into a successful drain.

The Linux controller also needs independent service-manager start fencing and a
cgroup inventory. Process exits, a lack of CLI processes, or zero transport
handlers alone cannot authorize promotion.
