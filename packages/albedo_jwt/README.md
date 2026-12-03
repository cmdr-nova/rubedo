# albedo_jwt

`albedo_jwt` signs JWTs and byte strings with an RSA private key using RS256.
The caller supplies claims and timestamps, and OTP `public_key` performs signing
without acquiring credentials.

[`albedo_jwt`](src/albedo_jwt.gleam) exports two functions, each accepting a PEM
key and returning the typed `KeyError` when given an invalid key:

- `rs256` signs compact JWTs.
- `sign` produces raw signatures.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
