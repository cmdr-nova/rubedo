//// Fixed scripts use their compiled SQL in the daemon. The isolated Marmot
//// bootstrap VM supplies expanded sources before running the initializers.

@internal
pub fn source(path: String, compiled: String) -> String {
  registered_source(#("albedo.marmot.script", path), compiled)
}

@internal
pub fn additions(
  path: String,
  compiled: #(String, List(#(String, String))),
) -> #(String, List(#(String, String))) {
  registered_source(#("albedo.marmot.additions", path), compiled)
}

@external(erlang, "persistent_term", "get")
fn registered_source(key: #(String, String), compiled: source) -> source
