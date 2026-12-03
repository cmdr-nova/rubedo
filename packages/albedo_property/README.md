# albedo_property

`albedo_property` runs qcheck properties under the repository's seed and budget
convention. Use this package from tests only, as a dev dependency.

[`albedo_property`](src/albedo_property.gleam) exports these functions:

- `run` checks a property against its gate budget with the gate's fixed seed.
  `ALBEDO_PROPERTY_SEED` and `ALBEDO_PROPERTY_CASES` override the gate's seed
  and budget, and a failure panics with the seed and budget in front of qcheck's
  report of the original and shrunk values.
- `budget` maps `ALBEDO_PROPERTY_SEED` and `ALBEDO_PROPERTY_CASES` to a seed and
  a case count.

See [the testing reference](../../robot-docs/testing.md#seeds-and-budgets).
