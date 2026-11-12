//// Reader crashes and caller termination cannot be forced through provider
//// HTTP scenarios. Exercise the real upload owner with controlled readers.

@external(erlang, "albedo_claude_files_test_support", "reader_failure_keeps_success")
pub fn reader_failure_keeps_success_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "caller_death_stops_readers")
pub fn caller_death_stops_readers_test() -> Nil
