# Go API generator

`apigen` generates the Go daemon protocol client and the shared API digest from
[`docs/openapi.yaml`](../../../docs/openapi.yaml).

## Generate and check

Run these commands from the repository root:

- `go -C cli/tools/apigen run .` reads the OpenAPI document via
  [`main.go`](main.go) and writes the generated files.
- `go -C cli/tools/apigen run . -check` fails when generated files differ from
  the checked-in outputs.

## Outputs and modules

The generator writes these outputs and uses these modules:

- [`api.gen.go`](../../internal/daemon/protocol/api.gen.go) and
  [`digest.gen.go`](../../internal/daemon/protocol/digest.gen.go) receive the
  generated Go client and protocol digest.
- [`api_digest.gleam`](../../../apps/albedo/src/albedo/http/api_digest.gleam)
  receives the daemon API digest.
- [`patches.go`](patches.go) emits patch-only presence fields and containing
  serializers in `patches.gen.go`, while response fields keep their ordinary
  types.
- [`metadata.go`](metadata.go) emits open problem constants, operation recovery
  helpers, and audience reference pages from the canonical operation metadata.
  Audience grouping does not change authorization.

## Client generation rules

An operation marked `x-albedo-go-client: false` has no Go request builder or
client method. Use that marker on operations that only the pairing process or
the web client calls. The marker does not change the API digest, the reference
pages, or the recovery table.

The generator adapts schemas for Go code generation, while the daemon adapter
owns response decoding and event socket framing.

See [the testing reference](../../../robot-docs/testing.md) and
[Change the HTTP API](../../../docs/contributing-api.md) for the contract
workflow.
