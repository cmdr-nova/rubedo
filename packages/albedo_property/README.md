# albedo_property

`albedo_property` runs qcheck properties under the repository's seed and budget
convention. Use it from tests only, as a dev dependency.

- [`albedo_property.run`](src/albedo_property.gleam) checks a property against
  its gate budget with the gate's fixed seed. `ALBEDO_PROPERTY_SEED` and
  `ALBEDO_PROPERTY_CASES` replace them. A failure panics with the seed and the
  budget in front of qcheck's report of the original and shrunk values.
- `budget` maps the two variables to a seed and a case count.

See [the testing reference](../../robot-docs/testing.md#seeds-and-budgets).
