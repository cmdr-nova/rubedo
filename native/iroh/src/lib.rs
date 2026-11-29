//! The versioned wire contract shared by the companion and browser.

use iroh::{
    EndpointId, PublicKey, RelayUrl, Signature,
    endpoint::{ConnectError, ConnectingError, Connection, ConnectionError, TransportErrorCode},
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

#[cfg(target_family = "wasm")]
mod browser;
pub mod pairing;
#[cfg(test)]
mod testgen;

/// The protocol version, offered as the QUIC ALPN. The companion accepts only
/// its own version, so a page and a companion from different builds fail the
/// TLS handshake, which [`protocol_refused`] recognizes, instead of misreading
/// each other's admission messages. A misread could otherwise end in a
/// refusal that makes the page forget its pairing. Give any change to the
/// admission stream or the streams after it a new version.
pub const ALPN: &[u8] = b"albedo/web/2";
pub const MAX_HEADERS: usize = 32 * 1024;
pub const MAX_BODY: usize = 64 * 1024 * 1024;
pub const MAX_SOCKET_MESSAGE: usize = 1024 * 1024;
pub const CHUNK_SIZE: usize = 32 * 1024;

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
pub type Headers = Vec<(String, String)>;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct Hello {
    pub signer: PublicKey,
    pub purpose: Purpose,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Purpose {
    Connect,
    Pair {
        code: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
}

/// The one message a browser sends on the admission stream: who it is, what
/// it asks for, and its signature over both, bound to this connection.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct SignIn {
    pub hello: Hello,
    pub proof: Signature,
}

/// The domain label that starts every proof, and the label of the keying
/// material exported for it. It names the protocol version, so a proof made
/// for another version never verifies.
const PROOF_LABEL: &[u8] = b"albedo web v2 browser proof";

/// The bytes a browser signs to prove its key on `connection`.
///
/// # Errors
///
/// Fails when the TLS session cannot export keying material.
pub fn proof_message(
    connection: &Connection,
    daemon: EndpointId,
    hello: &Hello,
) -> Result<Vec<u8>> {
    proof_transcript(daemon, &proof_binding(connection)?, hello)
}

/// Keying material exported from the TLS session, so a proof cannot be
/// replayed on another connection. Both ends derive it from the TLS 1.3
/// exporter secret, which covers both ends' random values and key shares.
/// It needs a finished handshake, so a proof can never ride in early data.
fn proof_binding(connection: &Connection) -> Result<[u8; 32]> {
    let mut binding = [0u8; 32];
    connection
        .export_keying_material(&mut binding, PROOF_LABEL, b"")
        .map_err(|_| "could not bind browser proof to the TLS connection")?;
    Ok(binding)
}

fn proof_transcript(daemon: EndpointId, binding: &[u8; 32], hello: &Hello) -> Result<Vec<u8>> {
    let mut message = PROOF_LABEL.to_vec();
    message.push(0);
    message.extend_from_slice(daemon.as_bytes());
    message.extend_from_slice(binding);
    serde_json::to_writer(&mut message, hello)?;
    Ok(message)
}

/// Checks a browser's sign-in on `connection`.
///
/// # Errors
///
/// Fails when the signature does not match or the proof cannot be built.
pub fn verify_proof(connection: &Connection, daemon: EndpointId, sign_in: &SignIn) -> Result<()> {
    verify_transcript(daemon, &proof_binding(connection)?, sign_in)
}

/// Checks that `sign_in.hello.signer` signed the transcript of these inputs.
fn verify_transcript(daemon: EndpointId, binding: &[u8; 32], sign_in: &SignIn) -> Result<()> {
    let message = proof_transcript(daemon, binding, &sign_in.hello)?;
    sign_in.hello.signer.verify(&message, &sign_in.proof)?;
    Ok(())
}

/// The TLS alert a server sends when it supports none of the offered ALPNs.
const NO_APPLICATION_PROTOCOL: u8 = 120;

/// Whether `error` is the companion refusing this build's [`ALPN`], which
/// means the page and the companion come from different builds.
pub fn protocol_refused(error: &ConnectError) -> bool {
    let closed = match error {
        ConnectError::Connecting {
            source: ConnectingError::ConnectionError { source, .. },
            ..
        }
        | ConnectError::Connection { source, .. } => source,
        _ => return false,
    };
    matches!(
        closed,
        ConnectionError::ConnectionClosed(close)
            if close.error_code == TransportErrorCode::crypto(NO_APPLICATION_PROTOCOL)
    )
}

/// The companion's answer on the admission stream.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Grant {
    Accepted,
    Denied,
    Unavailable,
    /// A pairing whose invitation another app has already redeemed.
    InvitationUsed,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct HttpRequest {
    pub method: String,
    pub path: String,
    pub headers: Headers,
    pub body_bytes: usize,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Request {
    Http(HttpRequest),
    Socket { path: String },
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct Response {
    pub status: u16,
    pub headers: Headers,
}

pub enum SocketKind {
    Text = 0,
    Binary = 1,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SocketMessage {
    Text(String),
    Binary(Vec<u8>),
}

/// `value` as the relay `serve` registers with. A refusal names the relay,
/// since the daemon logs it when the companion cannot start: an
/// `ALBEDO_IROH_RELAY` the parser refuses otherwise shows only as pairing
/// never becoming ready.
///
/// # Errors
///
/// Fails for a value that is not an HTTPS origin.
pub fn parse_relay(value: &str) -> Result<RelayUrl> {
    let relay: RelayUrl = value
        .parse()
        .map_err(|error| format!("cannot use the relay {value:?}: {error}"))?;
    let url = &*relay;
    if url.scheme() != "https"
        || !url.has_host()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(format!("cannot use the relay {value:?}: expected an HTTPS origin").into());
    }
    Ok(relay)
}

/// Whether a browser can open `value` as the web address of an invitation
/// link. `RelayUrl` parses with the `url` crate, which follows the WHATWG URL
/// standard and checks each `xn--` label as IDNA. Firefox checks those labels
/// too, while Chromium and WebKit skip the check, so this accepts only what all
/// three open. The daemon asks this through `albedo-iroh web` before it uses a
/// web address. Whether the address suits an invitation is the daemon's own
/// policy.
///
/// # Errors
///
/// Fails for a value the URL parser refuses.
pub fn check_web_address(value: &str) -> Result<()> {
    value
        .parse::<RelayUrl>()
        .map(|_| ())
        .map_err(|error| format!("cannot use the web address {value:?}: {error}").into())
}

/// `value` as the companion writes the relay it registers with, when
/// `parse_relay` accepts it.
///
/// # Errors
///
/// Fails when `parse_relay` refuses `value`.
pub fn canonical_relay(value: &str) -> Result<String> {
    Ok(parse_relay(value)?.to_string())
}

/// Writes `value` as one length-prefixed JSON frame.
///
/// # Errors
///
/// Fails for a frame over `MAX_HEADERS`, before writing anything, or when
/// the stream fails.
pub async fn write_json<T: Serialize>(
    stream: &mut (impl AsyncWrite + Unpin),
    value: &T,
) -> Result<()> {
    let bytes = serde_json::to_vec(value)?;
    stream
        .write_all(&frame_size(bytes.len(), MAX_HEADERS)?)
        .await?;
    stream.write_all(&bytes).await?;
    Ok(())
}

/// Reads one length-prefixed JSON frame.
///
/// # Errors
///
/// Fails for a missing, truncated, oversized, or malformed frame.
pub async fn read_json<T: DeserializeOwned>(stream: &mut (impl AsyncRead + Unpin)) -> Result<T> {
    let size = read_size(stream, MAX_HEADERS)
        .await?
        .ok_or("missing protocol message")?;
    let mut bytes = vec![0; size];
    stream.read_exact(&mut bytes).await?;
    Ok(serde_json::from_slice(&bytes)?)
}

/// Writes one length-prefixed socket message of `kind`.
///
/// # Errors
///
/// Fails for a message over `MAX_SOCKET_MESSAGE`, before writing anything, or
/// when the stream fails.
pub async fn write_socket_message(
    stream: &mut (impl AsyncWrite + Unpin),
    kind: SocketKind,
    bytes: &[u8],
) -> Result<()> {
    let mut prefix = [0; 5];
    prefix[..4].copy_from_slice(&frame_size(bytes.len() + 1, MAX_SOCKET_MESSAGE + 1)?);
    prefix[4] = kind as u8;
    stream.write_all(&prefix).await?;
    stream.write_all(bytes).await?;
    Ok(())
}

/// Reads one length-prefixed socket message, or `None` at the end of the
/// stream.
///
/// # Errors
///
/// Fails for a truncated, oversized, or malformed message.
pub async fn read_socket_message(
    stream: &mut (impl AsyncRead + Unpin),
) -> Result<Option<SocketMessage>> {
    let Some(size) = read_size(stream, MAX_SOCKET_MESSAGE + 1).await? else {
        return Ok(None);
    };
    let size = size.checked_sub(1).ok_or("missing socket message kind")?;
    let mut kind = [0];
    stream.read_exact(&mut kind).await?;
    let mut payload = vec![0; size];
    stream.read_exact(&mut payload).await?;
    match kind[0] {
        0 => Ok(Some(SocketMessage::Text(String::from_utf8(payload)?))),
        1 => Ok(Some(SocketMessage::Binary(payload))),
        _ => Err("invalid socket message kind".into()),
    }
}

fn frame_size(size: usize, max: usize) -> Result<[u8; 4]> {
    if size > max {
        return Err("message exceeds size limit".into());
    }
    Ok(u32::try_from(size)?.to_be_bytes())
}

/// Reads a frame's length prefix. A stream that ends before the first byte has
/// no more frames; one that ends inside the prefix is truncated.
async fn read_size(stream: &mut (impl AsyncRead + Unpin), max: usize) -> Result<Option<usize>> {
    let mut size = [0; 4];
    let mut filled = 0;
    while filled < size.len() {
        match stream.read(&mut size[filled..]).await? {
            0 if filled == 0 => return Ok(None),
            0 => return Err("truncated message size".into()),
            count => filled += count,
        }
    }
    let size = u32::from_be_bytes(size) as usize;
    if size > max {
        return Err("message exceeds size limit".into());
    }
    Ok(Some(size))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testgen::{self, Rng};
    use iroh::SecretKey;
    use serde_json::Value;
    use std::time::Duration;
    use tokio::{io::duplex, time::timeout};

    /// Long enough for a correct read of in-memory data; a reader that waits
    /// for bytes that never come fails at this bound instead of hanging.
    const READ_BOUND: Duration = Duration::from_secs(2);

    #[derive(Clone, Debug, PartialEq, Eq)]
    struct ProofInputs {
        daemon: EndpointId,
        binding: [u8; 32],
        hello: Hello,
    }

    impl ProofInputs {
        fn transcript(&self) -> Vec<u8> {
            proof_transcript(self.daemon, &self.binding, &self.hello).unwrap()
        }

        fn verify(&self, proof: &Signature) -> bool {
            let sign_in = SignIn {
                hello: self.hello.clone(),
                proof: *proof,
            };
            verify_transcript(self.daemon, &self.binding, &sign_in).is_ok()
        }
    }

    fn key(rng: &mut Rng) -> SecretKey {
        SecretKey::from_bytes(&rng.array())
    }

    fn purpose(rng: &mut Rng) -> Purpose {
        if rng.chance(1, 3) {
            return Purpose::Connect;
        }
        Purpose::Pair {
            code: rng.text(12),
            name: rng.chance(1, 2).then(|| rng.text(12)),
        }
    }

    fn proof_inputs(rng: &mut Rng) -> (SecretKey, ProofInputs) {
        let signer = key(rng);
        let inputs = ProofInputs {
            daemon: key(rng).public(),
            binding: rng.array(),
            hello: Hello {
                signer: signer.public(),
                purpose: purpose(rng),
            },
        };
        (signer, inputs)
    }

    /// Every way to change exactly one input.
    fn single_changes(rng: &mut Rng, inputs: &ProofInputs) -> Vec<(&'static str, ProofInputs)> {
        let mut changes = Vec::new();
        let mut change = |label, edit: &mut dyn FnMut(&mut ProofInputs)| {
            let mut changed = inputs.clone();
            edit(&mut changed);
            if changed != *inputs {
                changes.push((label, changed));
            }
        };
        let other_daemon = key(rng).public();
        change("daemon", &mut |i| i.daemon = other_daemon);
        let (at, bit) = (rng.below(32), 1 << rng.below(8));
        change("binding byte", &mut |i| i.binding[at] ^= bit);
        change("daemon and binding swapped", &mut |i| {
            let daemon = *i.daemon.as_bytes();
            if let Ok(binding) = PublicKey::from_bytes(&i.binding) {
                i.daemon = binding;
                i.binding = daemon;
            }
        });
        let other_signer = key(rng).public();
        change("signer", &mut |i| i.hello.signer = other_signer);
        let other_purpose = purpose(rng);
        change("purpose", &mut |i| i.hello.purpose = other_purpose.clone());
        change("purpose kind", &mut |i| {
            i.hello.purpose = match &i.hello.purpose {
                Purpose::Connect => Purpose::Pair {
                    code: String::new(),
                    name: None,
                },
                Purpose::Pair { .. } => Purpose::Connect,
            }
        });
        let suffix = rng.text(3);
        change("code", &mut |i| {
            if let Purpose::Pair { code, .. } = &mut i.hello.purpose {
                code.push('x');
                code.push_str(&suffix);
            }
        });
        change("name", &mut |i| {
            if let Purpose::Pair { name, .. } = &mut i.hello.purpose {
                *name = match name.take() {
                    None => Some(String::new()),
                    Some(_) => None,
                };
            }
        });
        changes
    }

    #[test]
    fn a_proof_verifies_only_for_the_inputs_it_signed() {
        testgen::run(
            "a_proof_verifies_only_for_the_inputs_it_signed",
            40,
            |rng| {
                let (signer, inputs) = proof_inputs(rng);
                let signature = signer.sign(&inputs.transcript());
                assert!(inputs.verify(&signature), "{inputs:?}");
                for (label, changed) in single_changes(rng, &inputs) {
                    assert!(!changed.verify(&signature), "{label}: {changed:?}");
                }
                // Another key's signature over the same transcript.
                let forged = key(rng).sign(&inputs.transcript());
                assert!(!inputs.verify(&forged), "{inputs:?}");
            },
        );
    }

    /// The proof text of protocol version 1, which signed a challenge from the
    /// companion between the daemon's endpoint ID and the binding.
    fn version_1_transcript(inputs: &ProofInputs, challenge: &[u8; 32]) -> Vec<u8> {
        let mut message = b"albedo web v1 browser proof\0".to_vec();
        message.extend_from_slice(inputs.daemon.as_bytes());
        message.extend_from_slice(challenge);
        message.extend_from_slice(&inputs.binding);
        serde_json::to_writer(&mut message, &inputs.hello).unwrap();
        message
    }

    #[test]
    fn a_version_1_proof_never_verifies() {
        testgen::run("a_version_1_proof_never_verifies", 40, |rng| {
            let (signer, inputs) = proof_inputs(rng);
            // Also the challenge a version 2 binding would line up with.
            for challenge in [rng.array(), inputs.binding] {
                let old = signer.sign(&version_1_transcript(&inputs, &challenge));
                assert!(!inputs.verify(&old), "{inputs:?}");
            }
        });
    }

    /// Pairs of hellos whose text fields hold the same characters with the
    /// boundary between them moved, or with one field's syntax inside another.
    fn boundary_hellos(rng: &mut Rng, signer: PublicKey) -> Vec<Hello> {
        let pair = |code: &str, name: Option<&str>| Hello {
            signer,
            purpose: Purpose::Pair {
                code: code.to_owned(),
                name: name.map(str::to_owned),
            },
        };
        let joined = format!("{}{}", rng.text(6), rng.text(6));
        let chars: Vec<char> = joined.chars().collect();
        let mut hellos = vec![
            Hello {
                signer,
                purpose: Purpose::Connect,
            },
            pair("", None),
            pair("", Some("")),
            pair(&joined, None),
            pair(&joined, Some("")),
            pair(r#"a","name":"b"#, None),
            pair("a", Some("b")),
            pair(r#"a"},"x":{"kind":"connect"#, None),
        ];
        for split in 0..=chars.len() {
            let code: String = chars[..split].iter().collect();
            let name: String = chars[split..].iter().collect();
            hellos.push(pair(&code, Some(&name)));
        }
        hellos
    }

    #[test]
    fn distinct_inputs_never_share_a_transcript() {
        testgen::run("distinct_inputs_never_share_a_transcript", 100, |rng| {
            let (_, base) = proof_inputs(rng);
            let mut all = vec![base.clone()];
            all.extend(single_changes(rng, &base).into_iter().map(|(_, i)| i));
            for hello in boundary_hellos(rng, base.hello.signer) {
                all.push(ProofInputs {
                    hello,
                    ..base.clone()
                });
            }
            // Bytes moved between the fixed-width fields.
            let mut shifted = base.clone();
            shifted.binding.rotate_right(1);
            all.push(shifted);
            for (i, a) in all.iter().enumerate() {
                for b in &all[i + 1..] {
                    if a != b {
                        assert_ne!(a.transcript(), b.transcript(), "{a:?}\n{b:?}");
                    }
                }
            }
        });
    }

    fn request(rng: &mut Rng) -> Request {
        if rng.chance(1, 4) {
            return Request::Socket { path: rng.text(40) };
        }
        let headers = (0..rng.below(6))
            .map(|_| (rng.text(10), rng.text(30)))
            .collect();
        Request::Http(HttpRequest {
            method: rng.text(8),
            path: rng.text(60),
            headers,
            body_bytes: rng.next() as usize >> rng.below(64),
        })
    }

    async fn encode_json<T: Serialize>(value: &T) -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        write_json(&mut bytes, value).await?;
        Ok(bytes)
    }

    #[tokio::test]
    async fn json_frames_round_trip() {
        testgen::run_async("json_frames_round_trip", 500, async |rng| {
            let values: Vec<Request> = (0..rng.between(1, 4)).map(|_| request(rng)).collect();
            let mut stream = Vec::new();
            for value in &values {
                stream.extend(encode_json(value).await.unwrap());
            }
            let mut reader = stream.as_slice();
            for value in &values {
                assert_eq!(read_json::<Request>(&mut reader).await.unwrap(), *value);
            }
            assert_eq!(reader, b"");
        })
        .await;
    }

    #[tokio::test]
    async fn json_frames_stop_at_the_size_limit() {
        // A JSON string of `size` bytes, quotes included.
        let string_of = |size: usize| "a".repeat(size - 2);
        let at_limit = encode_json(&string_of(MAX_HEADERS)).await.unwrap();
        assert_eq!(
            read_json::<String>(&mut at_limit.as_slice()).await.unwrap(),
            string_of(MAX_HEADERS)
        );
        // The writer refuses before writing anything.
        let mut written = Vec::new();
        assert!(
            write_json(&mut written, &string_of(MAX_HEADERS + 1))
                .await
                .is_err()
        );
        assert_eq!(written, b"");
    }

    /// Feeds only a length prefix and keeps the stream open, so a reader that
    /// waits for the body instead of checking the prefix runs into the bound.
    async fn refuses_prefix<T>(
        size: u32,
        read: impl AsyncFnOnce(&mut tokio::io::DuplexStream) -> Result<T>,
    ) {
        let (mut writer, mut reader) = duplex(64);
        writer.write_all(&size.to_be_bytes()).await.unwrap();
        let result = timeout(READ_BOUND, read(&mut reader))
            .await
            .unwrap_or_else(|_| panic!("waited for the body of a {size}-byte frame"));
        assert!(result.is_err(), "{size}");
        drop(writer);
    }

    #[tokio::test]
    async fn oversized_prefixes_are_refused_before_the_body() {
        let mut rng = Rng::new(testgen::seed("oversized_prefixes", 0));
        let mut json_sizes = vec![MAX_HEADERS as u32 + 1, u32::MAX];
        let mut socket_sizes = vec![MAX_SOCKET_MESSAGE as u32 + 2, u32::MAX];
        for _ in 0..50 {
            json_sizes.push(rng.between(MAX_HEADERS as u64 + 1, u32::MAX.into()) as u32);
            socket_sizes.push(rng.between(MAX_SOCKET_MESSAGE as u64 + 2, u32::MAX.into()) as u32);
        }
        for size in json_sizes {
            refuses_prefix(size, async |r| read_json::<Value>(r).await).await;
        }
        for size in socket_sizes {
            refuses_prefix(size, async |r| read_socket_message(r).await).await;
        }
    }

    #[tokio::test]
    async fn truncated_frames_are_errors() {
        testgen::run_async("truncated_frames_are_errors", 100, async |rng| {
            let json = encode_json(&request(rng)).await.unwrap();
            let mut socket = Vec::new();
            let payload = rng.text(30);
            write_socket_message(&mut socket, SocketKind::Text, payload.as_bytes())
                .await
                .unwrap();
            for cut in 1..json.len() {
                let (mut writer, mut reader) = duplex(json.len());
                writer.write_all(&json[..cut]).await.unwrap();
                drop(writer);
                let result = timeout(READ_BOUND, read_json::<Request>(&mut reader)).await;
                assert!(result.expect("hung").is_err(), "cut at {cut}");
            }
            for cut in 1..socket.len() {
                let (mut writer, mut reader) = duplex(socket.len());
                writer.write_all(&socket[..cut]).await.unwrap();
                drop(writer);
                let result = timeout(READ_BOUND, read_socket_message(&mut reader)).await;
                assert!(result.expect("hung").is_err(), "cut at {cut}");
            }
        })
        .await;
        // An empty stream has no frame, which only the socket reader accepts.
        assert!(read_json::<Value>(&mut [].as_slice()).await.is_err());
        assert_eq!(read_socket_message(&mut [].as_slice()).await.unwrap(), None);
    }

    #[tokio::test]
    async fn socket_messages_round_trip_up_to_the_limit() {
        let name = "socket_messages_round_trip_up_to_the_limit";
        let mut first = true;
        testgen::run_async(name, 300, async |rng| {
            let mut messages = Vec::new();
            for _ in 0..rng.between(0, 4) {
                messages.push(if rng.chance(1, 2) {
                    SocketMessage::Text(rng.text(40))
                } else {
                    let len = rng.below(200);
                    SocketMessage::Binary(rng.bytes(len))
                });
            }
            if std::mem::take(&mut first) {
                messages.push(SocketMessage::Binary(vec![7; MAX_SOCKET_MESSAGE]));
                messages.push(SocketMessage::Text("é".repeat(MAX_SOCKET_MESSAGE / 2)));
            }
            let mut stream = Vec::new();
            for message in &messages {
                let (kind, bytes) = match message {
                    SocketMessage::Text(text) => (SocketKind::Text, text.as_bytes()),
                    SocketMessage::Binary(bytes) => (SocketKind::Binary, bytes.as_slice()),
                };
                write_socket_message(&mut stream, kind, bytes)
                    .await
                    .unwrap();
            }
            let mut reader = stream.as_slice();
            for message in &messages {
                assert_eq!(
                    read_socket_message(&mut reader).await.unwrap().as_ref(),
                    Some(message)
                );
            }
            assert_eq!(read_socket_message(&mut reader).await.unwrap(), None);
        })
        .await;
        let mut written = Vec::new();
        let over = vec![0; MAX_SOCKET_MESSAGE + 1];
        assert!(
            write_socket_message(&mut written, SocketKind::Binary, &over)
                .await
                .is_err()
        );
        assert_eq!(written, b"");
    }

    #[tokio::test]
    async fn random_streams_never_panic_or_exceed_the_limits() {
        let name = "random_streams_never_panic_or_exceed_the_limits";
        testgen::run_async(name, 3000, async |rng| {
            let mut stream = match rng.below(3) {
                0 => {
                    let len = rng.below(64);
                    rng.bytes(len)
                }
                1 => {
                    let mut frame = encode_json(&request(rng)).await.unwrap();
                    rng.mutate(&mut frame);
                    frame
                }
                _ => {
                    // A small size prefix followed by random bytes.
                    let size = rng.below(48) as u32;
                    let mut frame = size.to_be_bytes().to_vec();
                    let len = rng.below(64);
                    frame.extend(rng.bytes(len));
                    frame
                }
            };
            if rng.chance(1, 4) {
                stream.truncate(rng.below(stream.len() + 1));
            }
            let declared = stream
                .get(..4)
                .map(|prefix| u32::from_be_bytes(prefix.try_into().unwrap()) as usize);
            let mut reader = stream.as_slice();
            if let Ok(value) = read_json::<Value>(&mut reader).await {
                let declared = declared.unwrap();
                assert!(declared <= MAX_HEADERS);
                assert_eq!(stream.len() - reader.len(), 4 + declared);
                assert_eq!(
                    serde_json::from_slice::<Value>(&stream[4..4 + declared]).unwrap(),
                    value
                );
            }
            let mut reader = stream.as_slice();
            match read_socket_message(&mut reader).await {
                Ok(Some(message)) => {
                    let declared = declared.unwrap();
                    assert!((1..=MAX_SOCKET_MESSAGE + 1).contains(&declared));
                    assert_eq!(stream.len() - reader.len(), 4 + declared);
                    let payload = &stream[5..4 + declared];
                    match message {
                        SocketMessage::Text(text) => {
                            assert_eq!(stream[4], 0);
                            assert_eq!(text.as_bytes(), payload);
                        }
                        SocketMessage::Binary(bytes) => {
                            assert_eq!(stream[4], 1);
                            assert_eq!(bytes, payload);
                        }
                    }
                }
                Ok(None) => assert_eq!(stream, b""),
                Err(_) => (),
            }
        })
        .await;
    }

    /// A web address a browser would refuse is refused: Firefox checks each
    /// `xn--` label, which the other engines skip.
    #[test]
    fn a_web_address_with_a_malformed_a_label_is_refused() {
        for refused in [
            "https://xn--0.example/",
            "https://xn--a-ecp.example/",
            "https://a.xn--/",
            "not a url",
        ] {
            assert!(check_web_address(refused).is_err(), "{refused}");
        }
        for accepted in [
            "https://xn--bcher-kva.example/app",
            "https://XN--BCHER-KVA.example",
            "http://localhost:8080/a%2Fb?x=1",
            "https://app.albedo.sh",
        ] {
            assert!(check_web_address(accepted).is_ok(), "{accepted}");
        }
    }

    /// The daemon saves a relay only after `albedo-iroh relay` accepts it, in
    /// the spelling this returns. A malformed A-label passes the daemon's own
    /// host check, so only this parser can refuse it; a valid one is kept.
    #[test]
    fn canonical_relay_refuses_a_malformed_a_label_and_keeps_a_valid_one() {
        assert!(canonical_relay("https://xn--0.example/").is_err());
        assert_eq!(
            canonical_relay("https://XN--BCHER-KVA.example").unwrap(),
            "https://xn--bcher-kva.example/"
        );
        assert_eq!(
            canonical_relay("https://relay.Example:443").unwrap(),
            "https://relay.example/"
        );
        assert_eq!(
            canonical_relay("https://127.0.0.1./").unwrap(),
            "https://127.0.0.1/"
        );
    }

    #[test]
    fn accepted_relays_are_https_origins_and_fixed_points() {
        let mut accepted = 0;
        testgen::run(
            "accepted_relays_are_https_origins_and_fixed_points",
            5000,
            |rng| {
                let input = relay_candidate(rng);
                let Ok(relay) = parse_relay(&input) else {
                    return;
                };
                accepted += 1;
                let url = &*relay;
                assert_eq!(url.scheme(), "https", "{input:?}");
                assert!(url.has_host() && url.host_str().is_some_and(|h| !h.is_empty()));
                assert!(
                    url.username().is_empty() && url.password().is_none(),
                    "{input:?}"
                );
                assert_eq!(url.path(), "/", "{input:?}");
                assert!(
                    url.query().is_none() && url.fragment().is_none(),
                    "{input:?}"
                );
                let again = parse_relay(&relay.to_string())
                    .unwrap_or_else(|error| panic!("{input:?} -> {relay}: {error}"));
                assert_eq!(again, relay, "{input:?}");
                assert_eq!(again.to_string(), relay.to_string(), "{input:?}");
            },
        );
        // The grammar must reach both outcomes often.
        assert!((500..4500).contains(&accepted), "{accepted}");
    }

    /// A URL-like string from a grammar that mostly produces near-valid relays.
    fn relay_candidate(rng: &mut Rng) -> String {
        let scheme = rng.pick(&[
            "https://",
            "https://",
            "https://",
            "HTTPS://",
            "http://",
            "wss://",
            "https:",
            "https:/",
            "https:///",
            "",
            "ftp://",
            " https://",
        ]);
        let userinfo = if rng.chance(1, 8) {
            *rng.pick(&["user@", ":pw@", "user:pw@", "@", "%40@"])
        } else {
            ""
        };
        let host = match rng.below(8) {
            0 => {
                let labels = rng.between(1, 4);
                (0..labels)
                    .map(|_| {
                        if rng.chance(1, 3) {
                            rng.between(0, 999).to_string()
                        } else {
                            let len = rng.between(1, 8) as usize;
                            rng.string_from(b"abcxyz019-", len)
                        }
                    })
                    .collect::<Vec<_>>()
                    .join(".")
            }
            1 => (0..4)
                .map(|_| rng.between(0, 300).to_string())
                .collect::<Vec<_>>()
                .join("."),
            2 => format!("0x{:x}", rng.next() as u32),
            3 => rng
                .pick(&[
                    "[::1]",
                    "[2001:db8::1]",
                    "[::ffff:10.0.0.1]",
                    "[fe80::1%25eth0]",
                    "[::1",
                    "::1",
                    "[]",
                    "[v1.x]",
                ])
                .to_string(),
            4 => rng
                .pick(&[
                    "relay.example",
                    "RELAY.Example.",
                    "xn--caf-dma.example",
                    "café.example",
                    "re lay.example",
                    "re\tlay.example",
                    "relay..example",
                    "",
                    "localhost",
                    "%72elay.example",
                ])
                .to_string(),
            5 => rng.text(10),
            _ => "relay.example".to_string(),
        };
        let port = match rng.below(4) {
            0 => format!(":{}", rng.between(0, 70000)),
            1 => ":".to_string(),
            2 => rng
                .pick(&[":443", ":0443", ":+1", ":-1", ": 1", ":1a"])
                .to_string(),
            _ => String::new(),
        };
        let path = if rng.chance(1, 4) {
            rng.pick(&[
                "/a", "/.", "/..", "/%2e", "/./", "//", "/a/..", "\\", "/ ", "/é",
            ])
            .to_string()
        } else if rng.chance(1, 2) {
            "/".to_string()
        } else {
            String::new()
        };
        let query = if rng.chance(1, 8) {
            *rng.pick(&["?", "?a=1", "?#"])
        } else {
            ""
        };
        let fragment = if rng.chance(1, 8) {
            *rng.pick(&["#", "#a"])
        } else {
            ""
        };
        let space = if rng.chance(1, 10) {
            *rng.pick(&[" ", "\t", "\n", "\u{a0}"])
        } else {
            ""
        };
        format!("{scheme}{userinfo}{host}{port}{path}{query}{fragment}{space}")
    }
}
