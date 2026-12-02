//// Top-level entry point for the `questions` extension.

import albedo_ext_questions/extension as questions
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  questions.extension()
}
