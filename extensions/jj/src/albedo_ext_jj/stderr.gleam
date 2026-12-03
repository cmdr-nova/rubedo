//// jj's error output, read once into what the extension decides on.

import gleam/string

/// Whether jj refused a template for lacking the `root` keyword, as jj 0.37
/// and 0.38 print it.
pub fn lacks_root_keyword(stderr: String) -> Bool {
  string.contains(stderr, "Keyword `root` doesn't exist")
  || string.contains(stderr, "Keyword \"root\" doesn't exist")
}
