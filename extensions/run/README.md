# albedo_ext_run

`albedo_ext_run` adds supervised program execution and job inspection to the
Python kernel.

- [`extension`](src/albedo_ext_run.gleam) returns the extension declaration.
- The [Python binding](../../python/albedo_plugins/run.py) exposes `run` for
  argument-vector execution and job handles for pipes, output reads, completion,
  and stopping.
- [`extension.gleam`](src/albedo_ext_run/extension.gleam) contributes the `jobs`
  host route and `/jobs` command with its client operation.
- [`service`](src/albedo_ext_run/service.gleam) exposes session job resources
  and stop requests. The core kernel owns the job book.

See [the kernel reference](../../robot-docs/kernel.md).
