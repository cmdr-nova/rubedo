//// Host-controlled background admission, independent of HTTP admission.

import albedo_env

pub fn configured() -> Bool {
  albedo_env.get("ALBEDO_RELEASE_BACKGROUND_FILE") != ""
}

pub fn accepting() -> Bool {
  permitted(albedo_env.get("ALBEDO_RELEASE_BACKGROUND_FILE"))
}

@external(erlang, "albedo_release_admission", "background_permitted")
fn permitted(path: String) -> Bool
