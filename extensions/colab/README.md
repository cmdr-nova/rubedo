# albedo_ext_colab

`albedo_ext_colab` manages Google Colab runtimes and connects their execution
environment through the remote extension.

- [`extension`](src/albedo_ext_colab.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_colab/extension.gleam) contributes Google
  OAuth login and the `colab.account` host route.
- The [Python binding](../../python/albedo_plugins/colab.py) exposes
  `instances`, `status`, `launch`, `stop`, and `connect`, plus runtime file
  access.
- [`accounts`](src/albedo_ext_colab/accounts.gleam) supplies signed-in account
  access. The extension requires `remote`.

See [the colab reference](../../robot-docs/colab.md).
