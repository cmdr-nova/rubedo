# aws_sigv4

`aws_sigv4` signs AWS service requests with Signature Version 4, excluding
S3-specific signing rules.

- [`aws_sigv4`](src/aws_sigv4.gleam) defines `Request` and `Credentials` as the
  signing inputs.
- `sign` returns headers for the supplied request, region, service, and
  timestamp.
- The caller acquires credentials and reads the clock. This package reads
  neither profiles nor environment variables.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
