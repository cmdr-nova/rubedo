import albedo_mist_probe
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// Starting mist loads glisten, mist's application start module and the
// supervisor tree, so the vendored dependency both compiled and runs.
pub fn starts_on_an_assigned_port_test() -> Nil {
  let assert Ok(#(_supervisor, port)) = albedo_mist_probe.start()
  assert port > 0
}
