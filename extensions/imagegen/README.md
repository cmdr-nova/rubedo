# albedo_ext_imagegen

`albedo_ext_imagegen` exposes provider-neutral raster image generation and
reference editing to Python. Driver extensions contribute `ImagegenPlugin`
implementations (for example, [`codex`](../codex/README.md)). The `imagegen`
extension is off by default, has no extension dependencies, declares
`Providers`, and creates no tables.

- [`extension`](src/albedo_ext_imagegen.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_imagegen/extension.gleam) starts daemon
  call admission and serves session-leased `imagegen` host routes.
- [`imagegen.py`](../../python/bindings/services/albedo_plugins/imagegen.py)
  reads local references, validates PNG responses, and publishes files
  atomically.

## Select a driver and generate

- `await imagegen.providers()` lists active `ImagegenPlugin` drivers.
- `await imagegen.generate(prompt, references=None, transparent_background=False, output=None, provider=None)`
  requires `provider` when multiple drivers are active and never falls back to
  another driver.
- `generate` writes PNG output up to 5 MiB
  (`output/imagegen/generated-<uuid>.png` by default) without overwriting
  existing paths or dangling symlinks. It returns
  `Record(path, mime_type, width, height, bytes, request_id, generation_id)`.
  Generating does not attach the file to the cell. Call
  `show_image(result.path)` separately.
- `await imagegen.references(after=0, limit=50)` pages transcript rows (`limit`
  `1..100`) to return session image references (`transcript:<seq>:<index>`).
  `generate` accepts up to 5 local PNG, JPEG, or WebP files (5 MiB combined) or
  transcript references (5 MiB each).
- Host and provider errors raise `ImagegenError`. Local validation and write
  errors raise standard Python exceptions.
  [Image generation calls](../codex/README.md) are not recorded in
  `provider_requests`
  ([provider requests](../../robot-docs/provider-requests.md#image-generation)).

## Cancellation and recovery

[`calls.gleam`](src/albedo_ext_imagegen/calls.gleam) supervises admission under
`supervisor_owner` and a `OneForAll` `static_supervisor`
(`restart_tolerance(intensity: 10, period: 60)`), pairing a named gate actor
(per-admission `process.new_name`) with an unnamed `factory_supervisor`
(`supervision.Temporary`, `timeout(0)`) for bounded per-call coordinators (8
active calls per session, 512 daemon-wide):

- `imagegen.begin` reserves a call ID (expiring after 1 minute if unclaimed),
  and `imagegen.generate` claims it once with a 600-second deadline.
- Callers and the supervisor must **not** automatically retry interrupted,
  cancelled, or uncertain calls because upstream generation may have consumed
  quota or billed.
- Reloading extensions preserves running calls when `imagegen` stays enabled.
  Active session leases monitor the gate PID and re-acquire their session hold
  if the supervisor restarts the gate. They also monitor the supervision tree's
  owner, from `supervisor_owner.start_owned`. It exits once the supervisor gives
  up or the store closes, and a lease then stops looking for a gate and only
  answers its own lifetime. Ending the session's last lease stops its calls,
  waiting at most 5 seconds per coordinator.
- If publication fails after receiving valid bytes (for example, `OSError` when
  linking the file), complete bytes remain in `.imagegen-*.png` and the
  exception names the recovery path.

## Related pages

- [Codex extension](../codex/README.md)
- [Plugins](../../robot-docs/plugins.md)
- [Provider requests](../../robot-docs/provider-requests.md#image-generation)
- [All robot docs](../../robot-docs/README.md)
