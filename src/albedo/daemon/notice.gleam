//// System notices injected into the transcript that direct the model without
//// appearing as user bubbles in the client view.

import gleam/string

const open = "<system-notice>"

const close = "</system-notice>"

/// `text` framed as a notice; text that already is one keeps its frame.
pub fn wrap(text: String) -> String {
  case string.starts_with(text, open) {
    True -> text
    False -> open <> text <> close
  }
}
