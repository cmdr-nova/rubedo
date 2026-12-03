# albedo_image

`albedo_image` inspects canonical base64 PNG, JPEG, and WebP payloads without
decoding their compressed pixels. [`albedo_image`](src/albedo_image.gleam)
exports these types and checks:

- `Image` metadata and `inspect(data, max_bytes)` report MIME type, dimensions,
  and decoded size.
- `matches` checks a payload against existing metadata under a byte limit.
- `base64_alphabet` checks the encoding alphabet.

Successful inspection does not guarantee that an image renderer accepts the
pixels.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
