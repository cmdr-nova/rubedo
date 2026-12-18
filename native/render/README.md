# albedo-render

`albedo-render` renders source ranges and compaction text as PNG pages and
resizes image inputs. The `view` and `snapcompact` extensions call this
executable.

[`src/main.rs`](src/main.rs) implements these CLI modes:

- `albedo-render FILE --start N --end N --out DIR` renders a source range, with
  options for columns, tabs, language, and page limits.
- `--snapcompact PATH` and `--snapcompact-dir PATH` render dense text frames
  with the supplied advance, pitch, and width.
- `--fit EDGE IMAGE --out DIR` resizes a PNG, JPEG, or WebP input to fit the
  requested edge limit and applies the input's EXIF orientation. With `--webp`,
  the lossy WebP output also fits the codec's 16,383-pixel edge limit. Resizing
  weights each source pixel's color by its alpha.

Standard output reports image paths and dimensions, and code-range output also
reports language and remaining lines. Errors go to standard error.

See [compaction](../../robot-docs/compaction.md) for frame use.

## Code rendering

The renderer colors the whole file before selecting a range, so a range that
starts inside a comment or string keeps its syntax colors. The default width is
79 columns. LF and CRLF end source lines, and the renderer displays a bare
carriage return as a replacement glyph. Long lines wrap with an arrow.

A source line that fits within `--max-rows` stays on one image. When every line
fits, the renderer uses the fewest images possible and aims for an even row
count across them. A line taller than `--max-rows` starts on a fresh image and
continues across images.

When the image limit stops a range, `remaining FIRST LAST` gives the range for
the next call. If the limit stops within a wrapped line, the report includes a
third field, `remaining FIRST LAST ROW`. Pass `FIRST` and `LAST` as `--start`
and `--end`, and pass `ROW` as `--start-row`. The display row counts from 1
within the first source line. Keep the source and wrapping options the same when
resuming.

The renderer measures tab stops from the start of each display row. A tab that
wraps advances to the first tab stop on the continuation row.

![Lines 86-104 of src/layout.rs, rendered with line 97 wrapped](example.png)

[`install.sh`](install.sh) builds with Cargo and installs the binary in
`apps/albedo/priv/bin`. `nix build .#render-remote` builds the static Linux
x86-64 and ARM64 binaries staged on remote kernels. On macOS, Nix
cross-compiles both binaries locally without a Linux builder.
