/// Interpretation of native process-group observations. Signal delivery and
/// transport exit are insufficient acknowledgments of resource termination.
import gleam/list
import gleam/string

pub type Outcome {
  ConfirmedTermination
  UnconfirmedCleanup(String)
}

/// Every requested identity must have exactly one verdict. An incomplete helper
/// response leaves cleanup owned, including when all reported groups are gone.
pub fn assess(
  expected: List(String),
  observed: List(#(String, Bool, String)),
) -> Outcome {
  let missing =
    list.filter(expected, fn(label) {
      list.count(observed, fn(item) { item.0 == label }) != 1
    })
  let failures =
    list.filter_map(observed, fn(item) {
      case item {
        #(_, True, _) -> Error(Nil)
        #(_, False, detail) -> Ok(detail)
      }
    })
  let failures = case missing {
    [] -> failures
    _ -> [
      "termination helper did not confirm every requested target: "
        <> string.join(missing, ", "),
      ..failures
    ]
  }
  case failures {
    [] -> ConfirmedTermination
    _ -> UnconfirmedCleanup(string.join(failures, "; "))
  }
}
