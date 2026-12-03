# Run (`albedo_ext_run`)

`"run"` ([`extension.gleam`](src/albedo_ext_run/extension.gleam), on by default)
adds supervised argument-vector process execution and job inspection to Python
kernels without shell expansion.

- **Requires**: `[]`
- **Uses**: `capability.History`, `capability.Inbox`, `capability.KernelJobs`,
  `capability.SessionState`
- **Tables**: `[]`
- **Plugins**: `ClientPlugin` (`/jobs`), `ServicePlugin`, `ToolPlugin` (`run`
  with `jobs` route), `CommandPlugin` (`/jobs`)

[`run.py`](../../python/albedo_plugins/run.py) provides `run(...)` and job
handles for piping, polling output, waiting on completion, and stopping jobs.
[`service.gleam`](src/albedo_ext_run/service.gleam) serves job inspection and
control routes while core owns the job book:

- `GET /extensions/run/sessions/{id}/jobs`
- `GET /extensions/run/sessions/{id}/jobs/recent`
- `GET /extensions/run/sessions/{id}/jobs/{job}/output`
- `POST /extensions/run/sessions/{id}/jobs/{job}/stop`

See [the detached kernel](../../robot-docs/kernel.md).
