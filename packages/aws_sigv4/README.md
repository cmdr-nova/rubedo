# aws_sigv4

`aws_sigv4` signs AWS service requests with Signature Version 4, excluding
S3-specific signing rules. The caller acquires credentials and reads the clock,
because this package reads neither profiles nor environment variables.

[`aws_sigv4`](src/aws_sigv4.gleam) exports these signing types and functions:

- `Request` and `Credentials` define the signing inputs.
- `sign` returns headers for the supplied request, region, service, and
  timestamp.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
