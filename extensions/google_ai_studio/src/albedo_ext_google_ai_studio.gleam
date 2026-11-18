//// Google AI Studio models on the native Gemini Developer API.

import albedo_ext_google_ai_studio/extension as studio
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  studio.extension()
}
