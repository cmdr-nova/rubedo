# albedo_ext_files

`albedo_ext_files` adds file reads, exact edits, and searches in the kernel
workspace, plus access to uploaded image bytes.

- [`extension`](src/albedo_ext_files.gleam) returns the extension declaration.
- The [Python binding](../../python/albedo_plugins/files.py) exposes
  `files.read`, `cat`, `ls`, `write`, and `edit`, plus asynchronous `find` and
  `paths` searches.
- [`extension.gleam`](src/albedo_ext_files/extension.gleam) contributes the
  `files` module and routes `files.image` to stored uploads through the host
  context.
- The declaration requires `run`, which supplies the process execution used by
  searches.

See [the files reference](../../robot-docs/files.md).
