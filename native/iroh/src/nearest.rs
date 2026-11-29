//! `albedo-iroh nearest <relay>...`: which of the candidate relays this
//! computer reaches fastest.
//!
//! The measurement is iroh's own. An endpoint built with several relays runs a
//! net report, which times each relay, and takes the one with the lowest
//! latency as its home relay. This command binds such an endpoint, waits a
//! bounded time for its first home relay, prints that relay in the spelling
//! `albedo-iroh relay` writes, and closes the endpoint. It accepts no
//! connections and keeps no state.

use std::time::Duration;

use albedo_iroh::{Result, parse_relay};
use iroh::{
    Endpoint, RelayMode, RelayUrl, Watcher,
    endpoint::{RelayStatus, presets},
};
use tokio::time;

/// How long the net report may take to name a home relay. iroh gives one
/// report five seconds, and a usable report from a working network arrives in
/// well under one.
const MEASURE_TIMEOUT: Duration = Duration::from_secs(6);

/// How long closing the endpoint may take before the process exits anyway.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

/// Parses every candidate, refusing the whole list when any one is not a relay
/// `serve` would use, or when there is none.
///
/// # Errors
///
/// Fails for an empty list or a candidate `parse_relay` refuses.
pub fn candidates(values: &[&str]) -> Result<Vec<RelayUrl>> {
    if values.is_empty() {
        return Err("name at least one relay".into());
    }
    values.iter().map(|value| parse_relay(value)).collect()
}

/// The relay iroh chose as home, as `serve --relay` would spell it, when it is
/// one of the candidates. `None` until iroh has chosen one.
pub fn chosen<'a>(
    home: impl IntoIterator<Item = &'a RelayUrl>,
    candidates: &[RelayUrl],
) -> Option<String> {
    home.into_iter()
        .find(|url| candidates.contains(url))
        .map(ToString::to_string)
}

/// Measures `candidates` and returns the closest.
///
/// # Errors
///
/// Fails when the endpoint cannot bind or no relay answers within
/// `MEASURE_TIMEOUT`.
pub async fn measure(candidates: Vec<RelayUrl>) -> Result<String> {
    let endpoint = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::custom(candidates.clone()))
        .bind()
        .await?;
    let mut home = endpoint.home_relay_status();
    let waited = time::timeout(MEASURE_TIMEOUT, async {
        let mut value = home.get();
        loop {
            if let Some(relay) = chosen(value.iter().map(RelayStatus::url), &candidates) {
                return Some(relay);
            }
            value = home.updated().await.ok()?;
        }
    })
    .await;
    let _ = time::timeout(CLOSE_TIMEOUT, endpoint.close()).await;
    match waited {
        Ok(Some(relay)) => Ok(relay),
        _ => Err("no relay answered in time".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn candidates_refuse_an_empty_list_and_any_unusable_relay() {
        assert!(candidates(&[]).is_err());
        assert!(candidates(&["https://relay.example.org", "http://relay.example.org"]).is_err());
        let parsed = candidates(&["https://Relay.Example.org:443", "https://b.example.org/"])
            .expect("both are HTTPS origins");
        let spelled: Vec<String> = parsed.iter().map(ToString::to_string).collect();
        assert_eq!(
            spelled,
            ["https://relay.example.org/", "https://b.example.org/"]
        );
    }

    #[test]
    fn only_a_candidate_counts_as_chosen() {
        let listed = candidates(&["https://a.example.org", "https://b.example.org"]).unwrap();
        let other = parse_relay("https://c.example.org").unwrap();
        assert_eq!(chosen([], &listed), None);
        assert_eq!(chosen([&other], &listed), None);
        assert_eq!(
            chosen([&other, &listed[1]], &listed).as_deref(),
            Some("https://b.example.org/")
        );
    }
}
