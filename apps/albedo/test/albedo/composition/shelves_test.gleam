import albedo/composition/shelves
import gleam/option.{Some}

pub fn built_in_shelves_include_honcho_and_photon_test() -> Nil {
  assert shelves.shelf("honcho", []) == "memory"
  assert shelves.shelf("photon", []) == "channels"
  let assert Some(_) = shelves.summary("honcho")
  let assert Some(_) = shelves.summary("photon")
  Nil
}
