//// Human-authored text and visible assistant replies in a committed transcript.

import gleam/option.{type Option}

pub type Speaker {
  Human
  Assistant
}

pub type Message {
  Message(seq: Int, timestamp: Option(Int), speaker: Speaker, text: String)
}

/// Advance to `through` even when the page contains no eligible messages.
pub type Page {
  Page(through: Int, messages: List(Message))
}
