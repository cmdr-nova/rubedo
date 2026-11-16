//// Artifact version policy stays here; `albedo_process/subscriptions` owns
//// subscription lifetime.

import albedo_process/subscriptions

/// Register before reading the artifact version to avoid missing an update.
pub fn listen(artifact: String) -> subscriptions.Subscription {
  subscriptions.subscribe("artifacts", artifact)
}

/// Wait for a change or timeout, releasing the subscription in either case.
pub fn wait(listening: subscriptions.Subscription, timeout: Int) -> Nil {
  subscriptions.wait(listening, timeout)
}

/// Release a subscription when the version read already settled the request.
pub fn close(listening: subscriptions.Subscription) -> Nil {
  subscriptions.close(listening)
}

/// Wake current artifact waiters after a save or deletion has committed.
pub fn changed(artifact: String) -> Nil {
  subscriptions.publish("artifacts", artifact)
}
