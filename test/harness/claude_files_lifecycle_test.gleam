//// Reader crashes and caller termination cannot be forced through provider
//// HTTP scenarios. Exercise the real upload owner with controlled readers.

@external(erlang, "albedo_claude_files_test_support", "reader_failure_keeps_success")
pub fn reader_failure_keeps_success_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "caller_death_stops_readers")
pub fn caller_death_stops_readers_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "concurrent_batches_merge")
pub fn concurrent_batches_merge_test() -> Nil

@external(erlang, "albedo_claude_files_test_support", "rejection_orders_after_upload")
pub fn rejection_orders_after_upload_test() -> Nil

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
