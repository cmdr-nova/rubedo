# albedo_jwt

`albedo_jwt` signs JWTs and byte strings with an RSA private key using RS256.
The caller supplies claims and timestamps.

- [`albedo_jwt`](src/albedo_jwt.gleam) exports `rs256` for compact JWTs and
  `sign` for raw signatures.
- Both functions accept a PEM key. Invalid keys return the typed `KeyError`.
- The implementation uses OTP `public_key` for signing and does not acquire
  credentials.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
