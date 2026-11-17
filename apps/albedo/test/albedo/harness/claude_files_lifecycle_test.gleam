//// Reader crashes and caller termination cannot be forced through provider
//// HTTP scenarios. Exercise the real upload owner with controlled readers.

@external(erlang, "albedo_claude_files_test_support", "reader_failure_keeps_success")
pub fn reader_failure_keeps_success_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "caller_death_stops_readers")
pub fn caller_death_stops_readers_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "busy_upload_does_not_block_requests")
pub fn busy_upload_does_not_block_requests_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "rejection_fences_late_upload")
pub fn rejection_fences_late_upload_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "restart_expiry_and_quarantine")
pub fn restart_expiry_and_quarantine_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "upload_limit_keeps_failures_inline")
pub fn upload_limit_keeps_failures_inline_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "multipart_partial_success_and_restart_reuse")
pub fn multipart_partial_success_and_restart_reuse_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "metadata_controls_inline_fallback")
pub fn metadata_controls_inline_fallback_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "failed_persistence_keeps_new_handle_inline")
pub fn failed_persistence_keeps_new_handle_inline_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "projection_snapshot_is_request_scoped")
pub fn projection_snapshot_is_request_scoped_test() -> Nil
