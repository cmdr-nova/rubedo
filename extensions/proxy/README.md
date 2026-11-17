# albedo_ext_proxy

`albedo_ext_proxy` exposes saved provider profiles through an OpenAI-compatible
HTTP service.

- [`extension`](src/albedo_ext_proxy.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_proxy/extension.gleam) registers
  `GET /extensions/proxy/v1/models`, model lookup beneath that path, and
  `POST /extensions/proxy/v1/chat/completions`.
- Requests carry their conversation and select a profile or a
  `<profile>/<model>` identifier. Responses stream as Chat Completions.
- The service uses the supplied model and upstream capabilities and applies its
  own request admission rules.

See [the proxy reference](../../robot-docs/proxy.md).
