# albedo_wire

`albedo_wire` holds Gleam types and directional JSON codecs for every
operation-referenced component schema in
[`docs/openapi.yaml`](../../docs/openapi.yaml): response schemas get encoders,
request and parameter schemas get decoders, and schemas used in both get both.
The daemon's HTTP handlers build these records and encode them, so the shape of
a response comes from the contract instead of hand-written `json.object` calls.

[`cli/tools/apigen`](../../cli/tools/apigen/README.md) generates every module
under `src/albedo_wire/`. Do not edit those modules. Change the contract or the
generator, then regenerate from the repository root:

```sh
go -C cli/tools/apigen run .
```

The generator runs `gleam format`, so `gleam` must be on `PATH`. Use
`nix develop` to get it. `go -C cli/tools/apigen run . -check`, which
`test/quick.sh api-generated` runs, fails when a checked-in module differs from
what the generator would write, and when a module the generator no longer writes
is still present.

## Hand-written code

Only [`src/albedo_wire.gleam`](src/albedo_wire.gleam) is hand-written. It holds:

- `Patch(a)`, the tri-state field of a PATCH body: `Keep` (absent), `Clear`
  (null), or `Set(a)`.
- the object builders the encoders call: `object`, `required`, `optional`, and
  `patch`. `optional` leaves an absent value out of the object, and `patch`
  writes `Clear` as null.
- the bounded decoders the generated decoders call, such as `text`, `integer`,
  `list_of`, `closed`, `constant_string`, `tag`, and `null`.

## Module layout

Each referenced schema lives in the module of the operations that use it. The
generator follows `$ref`s from each operation (including path-level parameters,
operation parameters, request bodies, and responses) and collects the
operation's tags:

- A schema that operations with one tag use goes in `albedo_wire/<tag>`, lower
  case, with hyphens and other separators turned into underscores (`web-search`
  becomes `web_search`).
- A schema that operations with several tags use goes in `albedo_wire/common`.
- Schemas that no operation references are omitted (`OmitUnreferenced: true`).

A schema refers only to schemas that the same operations reach, so a tagged
module imports at most `common`, and `common` imports no other generated module.
The modules have no import cycles. Moving a schema between modules only changes
its import path.

## Mapping rules

Names follow the schema: a response schema like `ModelPage` becomes the type
`ModelPage` with `encode_model_page`; a request schema gets `<name>_decoder()`,
and a schema used in both directions gets both. A schema nested inside another
one takes its owner's name plus its field name in UpperCamelCase:
`Model.cache_policy` becomes `ModelCachePolicy`.

| Schema                                     | Gleam                                                                                                                                                            |
| ------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| object with `properties`                   | record with one labelled field per property, in contract order                                                                                                   |
| `allOf`                                    | the members' properties and `required` lists merged into one record                                                                                              |
| `allOf` of one `$ref` plus annotations     | the referenced type (the contract uses this form to describe a property)                                                                                         |
| required property                          | field of the property's type                                                                                                                                     |
| required and nullable property             | `Option(a)`, written as null when `None`                                                                                                                         |
| optional property                          | `Option(a)`, left out of the object when `None`                                                                                                                  |
| optional and nullable property in a PATCH  | `Patch(a)`                                                                                                                                                       |
| property with `const`                      | no field; the encoder writes the constant and the decoder checks it                                                                                              |
| required property of `type: 'null'`        | no field; the encoder writes null and the decoder checks it                                                                                                      |
| optional property of `type: 'null'`        | `Option(Nil)`: `Some(Nil)` writes null and `None` leaves the property out                                                                                        |
| string or integer `enum`                   | custom type with one constructor per value, prefixed by the type name, plus `<name>_to_string` and `<name>_from_string` (`_to_int` and `_from_int` for integers) |
| `const` outside a property                 | enumeration of one value                                                                                                                                         |
| `oneOf` or `anyOf` with a discriminator    | custom type with one constructor per member                                                                                                                      |
| `oneOf` or `anyOf` without a discriminator | custom type with one constructor per member, decoded by trying the members in order                                                                              |
| `oneOf` of `required` sets on one object   | custom type with one record constructor per set                                                                                                                  |
| `type: [a, b]`                             | custom type with one constructor per JSON type                                                                                                                   |
| object with only `additionalProperties`    | `Dict(String, a)`                                                                                                                                                |
| schema with no type (`DynamicJSON`)        | `dynamic.Dynamic`, encoded through `albedo_json.to_json`                                                                                                         |
| array                                      | `List(a)`                                                                                                                                                        |
| `prefixItems` `[first]` plus `items`       | `#(first, List(rest))`                                                                                                                                           |
| `prefixItems` `[first, second]`            | `#(first, second)`                                                                                                                                               |

A schema is a PATCH body when its name ends in `Patch`, or when a `PATCH`
operation's request body refers to it. Its nested inline schemas are PATCH
bodies too. A PATCH field distinguishes an absent property from null only when
the property is nullable; a non-nullable optional PATCH property stays an
`Option`.

A union is discriminated when every member is an object that requires a string
`const` property, and the members' values for it differ. The generator prefers
`type`, then `kind`, then the first other candidate in alphabetical order. Each
constructor is named after its tag value. The decoder reads the tag first and
decodes only the matching member.

An undiscriminated union's decoder tries the members in contract order and takes
the first that accepts the JSON. That rule matches how the contract lists its
members, most specific first, but two members can accept the same JSON. Such a
value encodes the same way after a round trip, but it can decode as a different
constructor. Prefer adding a `const` discriminator to the contract over
depending on the member order.

An inline member without a `$ref` is named after a string constant it sets, or
else the first property it requires. Members whose names would collide are
numbered `Object1`, `Object2`, and so on.

## What decoders check

Decoders check:

- every required property, and every property's type
- no unknown property, when the schema has `additionalProperties: false` or
  `unevaluatedProperties: false`
- enumeration values, constants, and union tags
- `minLength` and `maxLength` in Unicode scalars, and `x-min-utf8-bytes` and
  `x-max-utf8-bytes` in UTF-8 bytes
- `minItems`, `maxItems`, and `maxProperties`
- integer and number `minimum` and `maximum`

Decoders do not check `pattern`, `format`, `propertyNames`, `if`/`then`/`else`,
`anyOf` constraints that narrow an object's required properties,
`x-max-encoded-bytes`, or `x-albedo-validation`. A handler that accepts a
request body checks those itself. Decoders do not fill in `default` values,
because an absent property decodes as `None`.

## What encoders do not do

Encoders do not truncate or check bounds. A handler builds a record from values
that already meet the contract, such as text shortened with
`albedo_bytes/scalars.take`.

## Lint

The [Gleam lint](../../robot-docs/gleam-lint.md) excludes the generated modules,
so fix generated code in the generator. It still checks `src/albedo_wire.gleam`
and the tests.

## Tests

- [`test/albedo_wire_test.gleam`](test/albedo_wire_test.gleam) checks the
  hand-written bounded decoders against models of their bounds.
- [`cli/tools/apigen/gleamgen/gleamgen_test.go`](../../cli/tools/apigen/gleamgen/gleamgen_test.go)
  checks directional codec generation, error handling, and module pruning.
- Live responses built with `albedo_wire` are validated against
  `docs/openapi.yaml` by the Go end-to-end suite (`testwire`).
