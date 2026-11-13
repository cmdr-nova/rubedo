//// One-shot keyed wakeups. These carry no data and retain no event history.

/// A subscription belongs to the process that creates it. Do not transfer it.
/// Closing it or owner death releases its registry entry and monitor.
pub type Subscription

/// Register before reading the state whose changes `publish` announces.
/// Namespaces must be stable extension identifiers, not dynamically made atoms.
/// Each call admits one subscription until wait, close, or owner death. There
/// is no global admission cap; callers must bound their concurrent requests.
@external(erlang, "albedo_sdk_subscriptions", "subscribe")
pub fn subscribe(namespace: String, key: String) -> Subscription

/// Wait at most `timeout` milliseconds, then close, including on timeout.
/// Wakeups coalesce. Re-read authoritative state after returning. Only the
/// subscribing process may call this, and timeout must be nonnegative.
@external(erlang, "albedo_sdk_subscriptions", "wait")
pub fn wait(subscription: Subscription, timeout: Int) -> Nil

/// Close without waiting. Returns after the notifier stops and any wake has
/// been removed from the caller's mailbox. Idempotent for its owner.
@external(erlang, "albedo_sdk_subscriptions", "close")
pub fn close(subscription: Subscription) -> Nil

/// Wake all current subscriptions in this namespace and key, at most once
/// each. Publish after committing state. Later subscribers see no past wake.
@external(erlang, "albedo_sdk_subscriptions", "publish")
pub fn publish(namespace: String, key: String) -> Nil
