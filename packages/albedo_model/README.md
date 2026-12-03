# albedo_model

`albedo_model` defines the provider-neutral request, response, replay, and error
types shared by the daemon and provider implementations. These modules define
each area:

- [`albedo_model`](src/albedo_model.gleam) defines `Request`, `Input`, `Tool`,
  `Options`, `Event`, `Turn`, `Usage`, `Error`, and image and replay values.
- [`albedo_model/replay`](src/albedo_model/replay.gleam) encodes replay messages
  and rewrites tool-call inputs.
- [`albedo_model/reasoning`](src/albedo_model/reasoning.gleam) preserves
  compatible reasoning fields.
- [`albedo_model/refusal`](src/albedo_model/refusal.gleam) decodes provider
  failures into typed refusals.
- [`albedo_model/cost`](src/albedo_model/cost.gleam) interprets and totals
  reported costs.
- [`albedo_model/size`](src/albedo_model/size.gleam) distinguishes provider
  counts from estimates and corrects estimates using observed usage.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
