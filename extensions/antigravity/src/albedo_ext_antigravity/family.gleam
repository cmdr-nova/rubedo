//// Model families by id prefix, and the quota meter each family draws on.

import gleam/bool
import gleam/string

pub type Family {
  Gemini
  Claude
  GptOss
}

pub fn of_id(id: String) -> Family {
  use <- bool.guard(when: string.starts_with(id, "claude-"), return: Claude)
  use <- bool.guard(when: string.starts_with(id, "gpt-oss-"), return: GptOss)
  Gemini
}

pub fn meter_name(fam: Family) -> String {
  case fam {
    Gemini -> "gemini"
    Claude -> "claude"
    GptOss -> "gpt-oss"
  }
}

pub fn meter_of_id(id: String) -> String {
  meter_name(of_id(id))
}
