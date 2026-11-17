# albedo_ext_warm

`albedo_ext_warm` repeats a session's last provider request while it waits for
children or background jobs, to refresh the provider's prompt cache.

- [`extension`](src/albedo_ext_warm.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_warm/extension.gleam) contributes settings
  and an owned managed worker.
- The worker observes session activity, evaluates the cached-token and TTL
  requirements, and sends reduced-output background requests.
- The contribution ends its worker during runtime cleanup. Warming spends
  provider usage and does not guarantee a cache hit.

See [the cache warming reference](../../robot-docs/cache-warming.md).
