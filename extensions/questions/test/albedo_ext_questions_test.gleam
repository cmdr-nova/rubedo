//// The question set rules are tested with the shared library
//// (`packages/albedo_questions/test`), and one daemon scenario
//// (`e2e/questions_test.py`) carries a blocking question through the routes
//// and the service.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
