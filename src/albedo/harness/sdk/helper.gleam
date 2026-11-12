//// One-shot Python helpers: runs a script from `priv/python` with the
//// daemon's interpreter and cleaned environment, sends it one request line
//// on stdin and collects its stdout until it exits. The helper is tied to
//// the calling process: if the caller dies or the wait runs out first, the
//// owner requests cancellation and waits up to five seconds for the Python
//// helper to kill its registered command groups. Cleanup failure is StartFailed.

/// How a helper run ended.
pub type Outcome {
  /// The helper exited with `status`, having written `output` to stdout.
  Exited(status: Int, output: String)
  /// Startup or cancellation cleanup failed.
  StartFailed(reason: String)
  /// The helper did not exit within the wait.
  TimedOut
}

/// Runs `script`, a file name in `priv/python`, with `request` and a newline
/// on its stdin, waiting at most `wait` milliseconds. `label` names the OS
/// process (`albedo-<label>`). The helper's stderr is not collected.
@external(erlang, "albedo_sdk_helper", "run")
pub fn run(
  script script: String,
  label label: String,
  request request: String,
  wait wait: Int,
) -> Outcome
