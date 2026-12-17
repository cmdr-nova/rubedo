# API generator

`apigen` generates the Go daemon protocol client, the shared API digest, and the
Gleam wire codecs from [`docs/openapi.yaml`](../../../docs/openapi.yaml).

## Generate and check

Run these commands from the repository root:

- `go -C cli/tools/apigen run .` reads the OpenAPI document via
  [`main.go`](main.go) and writes the generated files.
- `go -C cli/tools/apigen run . -check` fails when generated files differ from
  the checked-in outputs, or when a generated Gleam directory or the Go protocol
  package holds obsolete generator output.

Both commands run `gleam format` on the Gleam output, so `gleam` must be on
`PATH`. `nix develop` provides it.

## Outputs and modules

The generator writes these outputs and uses these modules:

- [`split.go`](split.go) groups Go client declarations by the operations that
  use them. Shared declarations go in
  [`api.gen.go`](../../internal/daemon/protocol/api.gen.go) and domain-specific
  types and builders go in `api_*.gen.go` beside it. Generation removes obsolete
  domain files.
- [`digest.gen.go`](../../internal/daemon/protocol/digest.gen.go) receives the
  protocol digest.
- [`api_digest.gleam`](../../../apps/albedo/src/albedo/http/api_digest.gleam)
  receives the daemon API digest.
- [`patches.go`](patches.go) emits patch-only presence fields and containing
  serializers in `patches.gen.go`, while response fields keep their ordinary
  types.
- [`metadata.go`](metadata.go) emits open problem constants, operation recovery
  helpers, and audience reference pages from the canonical operation metadata.
  Audience grouping does not change authorization.
- [`gleamgen/config.go`](gleamgen/config.go) defines the standalone `gleamgen`
  package entry point and `Config` (package names, output directories,
  directional `CodecMode`, `OmitUnreferenced`, headers, and optional regex
  pattern samples) with no repository-specific coupling.
- [`gleamgen/model.go`](gleamgen/model.go) reads the component schemas in
  document order and maps each one to a Gleam record, enumeration, union, or
  alias. It assigns each schema to a module by the tags of the operations that
  reach it and tracks request vs. response reachability for directional codecs.
- [`gleamgen/codecs.go`](gleamgen/codecs.go) writes the types, encoders, and
  decoders under
  [`packages/albedo_wire/src/albedo_wire/`](../../../packages/albedo_wire/README.md).
  Albedo runs in `CodecServer` mode with `OmitUnreferenced: true`.
- [`gleamgen/values.go`](gleamgen/values.go) writes optional qcheck value
  generators and per-schema cases when `Config.ValuesPackage` is set (requires
  `CodecBoth`). Albedo leaves it unset to avoid checking in generated test
  scaffolding.

## Gleam generation rules

The [`albedo_wire` README](../../../packages/albedo_wire/README.md) states how
schemas map to Gleam. Change a rule there in the same change as the generator.

The generator stops with an error, rather than writing a looser type, when the
contract uses a shape it does not map: a `prefixItems` tuple other than
`[first, ..rest]` or `[first, second]`, more than one `if`/`then`/`else` on an
object, a recursive schema, a property `const` other than a string, an integer,
or null, two schemas or fields that would share a Gleam name, an operation tag
named `cases` when it writes generators, or a string `pattern` without samples
in `Config.PatternSamples` when generating value generators. The generator
checks each sample against its pattern and bounds.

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
