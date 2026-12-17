//! Pairing data the browser binding reads: the invitation link, the saved
//! host record, and the companion's grant. These checks decide what the
//! browser trusts, so they are kept free of JavaScript types and compiled on
//! every target, where `cargo test` covers them.

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use iroh::{EndpointId, RelayUrl};
use serde::{Deserialize, Serialize};

use crate::{Grant, parse_relay};

/// The longest encoded invitation the decoder reads.
pub const MAX_INVITATION: usize = 4096;
/// The invitation format this reader understands.
pub const INVITATION_VERSION: u8 = 2;
pub const MAX_NAME: usize = 32;

/// Why pairing data was refused. The browser reports every case the same way;
/// the variants exist so tests can tell which check refused an input.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
    TooLong,
    Base64,
    /// The bytes of an invitation, or the JSON of a saved host, are not laid
    /// out as the format says: too short, too long, or missing a field.
    Layout,
    Version,
    EndpointId,
    Relay,
    Name,
}

/// A decoded invitation link. The name and expiry are optional, but a link
/// that carries a name carries it valid: no producer writes a bad one, so a
/// bad one means the link was altered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Invitation {
    pub endpoint_id: EndpointId,
    pub relay: RelayUrl,
    /// The one-time code as the daemon compares it: base64url without padding
    /// of 32 bytes.
    pub code: String,
    pub name: Option<String>,
    pub expires_at: Option<u64>,
}

impl Invitation {
    /// The record the page saves to reconnect after pairing.
    #[must_use]
    pub fn host(&self) -> Host {
        Host {
            v: 1,
            endpoint_id: self.endpoint_id,
            relay: self.relay.clone(),
        }
    }
}

/// The saved address of a paired daemon. Its JSON form is what the page
/// stores, and `pair` compares it byte for byte with the reviewed host.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct Host {
    pub v: u8,
    pub endpoint_id: EndpointId,
    pub relay: RelayUrl,
}

impl Host {
    /// Checks the version and the relay of a decoded record.
    ///
    /// # Errors
    ///
    /// Returns [`Invalid::Version`] or [`Invalid::Relay`].
    pub fn validate(&self) -> Result<(), Invalid> {
        if self.v != 1 {
            return Err(Invalid::Version);
        }
        parse_relay(&self.relay.to_string()).map_err(|_| Invalid::Relay)?;
        Ok(())
    }
}

/// Reads a saved host record.
///
/// # Errors
///
/// Returns [`Invalid::Layout`] for text that is not a host record, or the
/// reason [`Host::validate`] refuses it.
pub fn read_host(json: &str) -> Result<Host, Invalid> {
    let host: Host = serde_json::from_str(json).map_err(|_| Invalid::Layout)?;
    host.validate()?;
    Ok(host)
}

/// The bytes of an invitation not yet read.
struct Bytes<'a>(&'a [u8]);

impl<'a> Bytes<'a> {
    fn take(&mut self, len: usize) -> Result<&'a [u8], Invalid> {
        if len > self.0.len() {
            return Err(Invalid::Layout);
        }
        let (head, rest) = self.0.split_at(len);
        self.0 = rest;
        Ok(head)
    }

    fn array<const N: usize>(&mut self) -> Result<[u8; N], Invalid> {
        Ok(self.take(N)?.try_into().expect("take returns N bytes"))
    }
}

/// Decodes the invitation in a `#pair=` link: base64url without padding of
///
/// - one byte, the format version, 2;
/// - 32 bytes, the daemon's endpoint id;
/// - 32 bytes, the one-time code;
/// - 4 bytes, big-endian, the expiry in Unix seconds, or 0 for none;
/// - 2 bytes, big-endian, the relay's length, then the relay as UTF-8;
/// - 1 byte, the name's length, 0 for none, then the name.
///
/// Nothing may follow the name. `albedo pair` (`cli/internal/cli/web_pair.go`)
/// and the settings screen (`web/src/lib/pairing/invitation.ts`) write this layout, and
/// `test/fixtures/pairing-invitations.json` holds cases all three sides check.
///
/// # Errors
///
/// Returns the first rule the text breaks.
pub fn read_invitation(text: &str) -> Result<Invitation, Invalid> {
    if text.len() > MAX_INVITATION {
        return Err(Invalid::TooLong);
    }
    let bytes = URL_SAFE_NO_PAD.decode(text).map_err(|_| Invalid::Base64)?;
    let mut rest = Bytes(&bytes);
    // A later version may lay out the rest differently, so it is checked first.
    if rest.array::<1>()? != [INVITATION_VERSION] {
        return Err(Invalid::Version);
    }
    let endpoint_id = rest.array::<32>()?;
    let code = rest.array::<32>()?;
    // An expiry of 32 bits ends before 2107, well inside what a JavaScript
    // `Date` holds, so any value but 0 is taken as given.
    let expires_at = u32::from_be_bytes(rest.array()?);
    let relay_len = u16::from_be_bytes(rest.array()?);
    let relay = rest.take(relay_len.into())?;
    let [name_len] = rest.array()?;
    let name = rest.take(name_len.into())?;
    if !rest.0.is_empty() {
        return Err(Invalid::Layout);
    }
    let endpoint_id = EndpointId::from_bytes(&endpoint_id).map_err(|_| Invalid::EndpointId)?;
    let relay = std::str::from_utf8(relay)
        .ok()
        .and_then(|relay| parse_relay(relay).ok())
        .ok_or(Invalid::Relay)?;
    let name = match name_len {
        0 => None,
        _ => match std::str::from_utf8(name) {
            Ok(name) if valid_name(name) => Some(name.to_owned()),
            _ => return Err(Invalid::Name),
        },
    };
    Ok(Invitation {
        endpoint_id,
        relay,
        code: URL_SAFE_NO_PAD.encode(code),
        name,
        expires_at: (expires_at != 0).then_some(expires_at.into()),
    })
}

#[must_use]
pub fn valid_name(name: &str) -> bool {
    (1..=MAX_NAME).contains(&name.len())
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
}

/// How the browser reports a grant that does not admit it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The invitation expired, was revoked, or was otherwise refused.
    InvitationDenied,
    /// Another app already redeemed the invitation.
    InvitationUsed,
    /// The daemon no longer lists this browser.
    GrantDenied,
}

/// The refusal for a grant that was not accepted, or `None` when the grant
/// admits the browser or the companion could not decide.
#[must_use]
pub fn refusal(grant: Grant, pairing: bool) -> Option<Refusal> {
    match (grant, pairing) {
        (Grant::Accepted | Grant::Unavailable, _) => None,
        (Grant::Denied, true) => Some(Refusal::InvitationDenied),
        (Grant::InvitationUsed, true) => Some(Refusal::InvitationUsed),
        (Grant::Denied | Grant::InvitationUsed, false) => Some(Refusal::GrantDenied),
    }
}

#[cfg(all(test, not(target_family = "wasm")))]
mod tests {
    use super::*;
    use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE};
    use iroh::SecretKey;
    use proptest::prelude::*;
    use serde_json::{Value, json};

    const FIXTURE: &str = include_str!("../../../test/fixtures/pairing-invitations.json");
    const NAME_ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-";
    const BASE64URL: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

    /// An invitation's fields as raw bytes, before any check.
    #[derive(Clone, Debug)]
    struct Fields {
        version: u8,
        endpoint_id: [u8; 32],
        code: [u8; 32],
        expires_at: u32,
        relay: Vec<u8>,
        name: Vec<u8>,
    }

    impl Fields {
        fn encode(&self) -> Vec<u8> {
            let mut bytes = vec![self.version];
            bytes.extend(self.endpoint_id);
            bytes.extend(self.code);
            bytes.extend(self.expires_at.to_be_bytes());
            bytes.extend(u16::try_from(self.relay.len()).unwrap().to_be_bytes());
            bytes.extend(&self.relay);
            bytes.push(u8::try_from(self.name.len()).unwrap());
            bytes.extend(&self.name);
            bytes
        }

        fn text(&self) -> String {
            URL_SAFE_NO_PAD.encode(self.encode())
        }
    }

    #[derive(Clone, Debug)]
    enum ByteEdit {
        FlipBit { index: usize, bit: u8 },
        Truncate(usize),
        Duplicate { start: usize, len: usize, at: usize },
        Delete { start: usize, len: usize },
        Insert { at: usize, byte: u8 },
    }

    impl ByteEdit {
        fn apply(&self, input: &mut Vec<u8>) {
            if input.is_empty() {
                if let Self::Insert { byte, .. } = *self {
                    input.push(byte);
                } else {
                    input.push(0);
                }
                return;
            }
            match *self {
                Self::FlipBit { index, bit } => {
                    let at = index % input.len();
                    input[at] ^= 1 << bit;
                }
                Self::Truncate(len) => input.truncate(len % input.len()),
                Self::Duplicate { start, len, at } => {
                    let start = start % input.len();
                    let end = start + (len % (input.len() - start)) + 1;
                    let copy = input[start..end].to_vec();
                    let at = at % (input.len() + 1);
                    input.splice(at..at, copy);
                }
                Self::Delete { start, len } => {
                    let start = start % input.len();
                    let end = start + (len % (input.len() - start)) + 1;
                    input.drain(start..end);
                }
                Self::Insert { at, byte } => {
                    let at = at % (input.len() + 1);
                    input.insert(at, byte);
                }
            }
        }
    }

    fn byte_edit() -> impl Strategy<Value = ByteEdit> {
        prop_oneof![
            (any::<usize>(), 0u8..8).prop_map(|(index, bit)| ByteEdit::FlipBit { index, bit }),
            any::<usize>().prop_map(ByteEdit::Truncate),
            (any::<usize>(), any::<usize>(), any::<usize>())
                .prop_map(|(start, len, at)| ByteEdit::Duplicate { start, len, at }),
            (any::<usize>(), any::<usize>())
                .prop_map(|(start, len)| ByteEdit::Delete { start, len }),
            (any::<usize>(), any::<u8>()).prop_map(|(at, byte)| ByteEdit::Insert { at, byte }),
        ]
    }

    fn endpoint_id() -> impl Strategy<Value = EndpointId> {
        any::<[u8; 32]>().prop_map(|bytes| SecretKey::from_bytes(&bytes).public())
    }

    fn relay() -> impl Strategy<Value = String> {
        let host = prop::sample::select(&[
            "use1-1.relay.n0.iroh.link",
            "relay.example",
            "r.example.com",
            "10.0.0.1",
            "[::1]",
            "[2001:db8::7]",
            "xn--caf-dma.example",
            "a1.b2.example",
        ]);
        let port = prop_oneof![
            Just(String::new()),
            Just(":443".to_owned()),
            (1u16..=65535).prop_map(|port| format!(":{port}")),
        ];
        let slash = prop::sample::select(&["", "/"]);
        (host, port, slash).prop_map(|(host, port, slash)| format!("https://{host}{port}{slash}"))
    }

    /// The fields of a valid invitation, as the daemon issues them.
    fn valid_fields() -> impl Strategy<Value = Fields> {
        let name = prop_oneof![
            Just(Vec::new()),
            prop::collection::vec(prop::sample::select(NAME_ALPHABET), 1..=MAX_NAME),
        ];
        let expires_at = prop_oneof![Just(0u32), 1u32..=u32::MAX];
        (endpoint_id(), any::<[u8; 32]>(), expires_at, relay(), name).prop_map(
            |(endpoint_id, code, expires_at, relay, name)| Fields {
                version: INVITATION_VERSION,
                endpoint_id: *endpoint_id.as_bytes(),
                code,
                expires_at,
                relay: relay.into_bytes(),
                name,
            },
        )
    }

    /// Every property the browser relies on in a decoded invitation.
    fn assert_well_formed(invite: &Invitation, input: &str) {
        let id = invite.endpoint_id.to_string();
        assert_eq!(id.len(), 64, "{input}");
        assert!(
            id.bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')),
            "{input}"
        );
        // The code is the daemon's spelling of 32 bytes.
        let code = URL_SAFE_NO_PAD.decode(&invite.code).unwrap();
        assert_eq!(code.len(), 32, "{input}");
        assert_eq!(URL_SAFE_NO_PAD.encode(&code), invite.code, "{input}");
        let relay = &*invite.relay;
        assert_eq!(relay.scheme(), "https", "{input}");
        assert!(relay.has_host(), "{input}");
        assert!(relay.username().is_empty() && relay.password().is_none());
        assert_eq!(relay.path(), "/", "{input}");
        assert!(relay.query().is_none() && relay.fragment().is_none());
        if let Some(name) = &invite.name {
            assert!(valid_name(name), "{input}");
        }
        assert_ne!(invite.expires_at, Some(0), "{input}");
        // The saved host is accepted when the page reconnects.
        let host = serde_json::to_string(&invite.host()).unwrap();
        assert_eq!(read_host(&host), Ok(invite.host()), "{input}");
    }

    fn assert_decodes_to(invite: &Invitation, fields: &Fields) {
        assert_eq!(invite.endpoint_id.as_bytes(), &fields.endpoint_id);
        let relay = std::str::from_utf8(&fields.relay).unwrap();
        assert_eq!(invite.relay, parse_relay(relay).unwrap());
        assert_eq!(URL_SAFE_NO_PAD.decode(&invite.code).unwrap(), fields.code);
        let name =
            (!fields.name.is_empty()).then(|| String::from_utf8(fields.name.clone()).unwrap());
        assert_eq!(invite.name, name);
        assert_eq!(
            invite.expires_at,
            (fields.expires_at != 0).then_some(fields.expires_at.into())
        );
    }

    #[derive(Clone, Debug)]
    struct ViolationInputs {
        later_version: u8,
        relay_corrupt_at: usize,
        long_name: Vec<u8>,
    }

    type Violation = (&'static str, Invalid, fn(&mut Fields, &ViolationInputs));

    /// One change that breaks exactly one constraint, and the check that must
    /// refuse it.
    fn violations() -> Vec<Violation> {
        fn relay(fields: &mut Fields, relay: &str) {
            fields.relay = relay.as_bytes().to_vec();
        }
        fn name(fields: &mut Fields, name: &str) {
            fields.name = name.as_bytes().to_vec();
        }
        vec![
            ("version 0", Invalid::Version, |f, _| f.version = 0),
            ("version 1", Invalid::Version, |f, _| f.version = 1),
            ("a later version", Invalid::Version, |f, v| {
                f.version = v.later_version;
            }),
            ("endpoint off the curve", Invalid::EndpointId, |f, _| {
                f.endpoint_id = off_curve();
            }),
            ("relay http", Invalid::Relay, |f, _| {
                relay(f, "http://relay.example/");
            }),
            ("relay wss", Invalid::Relay, |f, _| {
                relay(f, "wss://relay.example/");
            }),
            ("relay path", Invalid::Relay, |f, _| {
                relay(f, "https://relay.example/relay");
            }),
            ("relay query", Invalid::Relay, |f, _| {
                relay(f, "https://relay.example/?a=1");
            }),
            ("relay empty query", Invalid::Relay, |f, _| {
                relay(f, "https://relay.example/?");
            }),
            ("relay fragment", Invalid::Relay, |f, _| {
                relay(f, "https://relay.example/#a");
            }),
            ("relay user", Invalid::Relay, |f, _| {
                relay(f, "https://user@relay.example/");
            }),
            ("relay password", Invalid::Relay, |f, _| {
                relay(f, "https://:pw@relay.example/");
            }),
            ("relay port 65536", Invalid::Relay, |f, _| {
                relay(f, "https://relay.example:65536/");
            }),
            ("relay port text", Invalid::Relay, |f, _| {
                relay(f, "https://relay.example:https/");
            }),
            ("relay octet 256", Invalid::Relay, |f, _| {
                relay(f, "https://10.0.0.256/");
            }),
            ("relay without host", Invalid::Relay, |f, _| {
                relay(f, "https:///");
            }),
            ("relay not a URL", Invalid::Relay, |f, _| {
                relay(f, "relay.example");
            }),
            ("empty relay", Invalid::Relay, |f, _| relay(f, "")),
            ("relay not UTF-8", Invalid::Relay, |f, v| {
                let at = v.relay_corrupt_at % f.relay.len();
                f.relay[at] = 0xff;
            }),
            ("name of 33", Invalid::Name, |f, v| {
                f.name = v.long_name.clone();
            }),
            ("name with a dot", Invalid::Name, |f, _| name(f, "my.host")),
            ("name with _", Invalid::Name, |f, _| name(f, "my_host")),
            ("name with a space", Invalid::Name, |f, _| {
                name(f, "my host");
            }),
            ("name with é", Invalid::Name, |f, _| name(f, "café")),
            ("name with a line break", Invalid::Name, |f, _| {
                name(f, "host\n");
            }),
            ("name not UTF-8", Invalid::Name, |f, _| {
                f.name = b"host\xff".to_vec();
            }),
        ]
    }

    /// The first 32 bytes, counting up, that are not an Ed25519 point.
    fn off_curve() -> [u8; 32] {
        (0u8..)
            .map(|first| {
                let mut bytes = [0u8; 32];
                bytes[0] = first;
                bytes
            })
            .find(|bytes| EndpointId::from_bytes(bytes).is_err())
            .unwrap()
    }

    fn length_past_end_case() -> impl Strategy<Value = (Fields, u16, u8)> {
        valid_fields().prop_flat_map(|fields| {
            let bytes = fields.encode();
            let at = 1 + 32 + 32 + 4;
            let past = u16::try_from(bytes.len() - at - 2 + 1).unwrap();
            let name_past = u8::try_from(fields.name.len() + 1).unwrap();
            (Just(fields), past..=u16::MAX, name_past..=u8::MAX)
        })
    }

    fn mutated_link_input() -> impl Strategy<Value = String> {
        prop_oneof![
            // Random base64url text.
            prop::collection::vec(prop::sample::select(BASE64URL), 0..400)
                .prop_map(|bytes| String::from_utf8(bytes).expect("ASCII base64url")),
            // Random bytes, mostly not UTF-8 safe as text.
            prop::collection::vec(any::<u8>(), 0..200)
                .prop_map(|bytes| String::from_utf8_lossy(&bytes).into_owned()),
            // A mutated encoding.
            (valid_fields(), prop::collection::vec(byte_edit(), 1..=3)).prop_map(
                |(fields, edits)| {
                    let mut text = fields.text().into_bytes();
                    for edit in edits {
                        edit.apply(&mut text);
                    }
                    String::from_utf8_lossy(&text).into_owned()
                },
            ),
            // A valid encoding of mutated bytes.
            (valid_fields(), byte_edit()).prop_map(|(fields, edit)| {
                let mut bytes = fields.encode();
                edit.apply(&mut bytes);
                URL_SAFE_NO_PAD.encode(bytes)
            }),
        ]
    }

    proptest! {
        #![proptest_config(crate::property::config(500))]

        #[test]
        fn valid_invitations_decode_to_their_fields(fields in valid_fields()) {
            let input = fields.text();
            let invite = read_invitation(&input).unwrap_or_else(|error| {
                panic!("{error:?} for {fields:?}");
            });
            assert_decodes_to(&invite, &fields);
            assert_well_formed(&invite, &input);
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(50))]

        #[test]
        fn every_truncation_and_any_trailing_byte_breaks_the_layout(
            fields in valid_fields(),
            trailing in prop::collection::vec(any::<u8>(), 1..=3),
        ) {
            let bytes = fields.encode();
            for len in 0..bytes.len() {
                let input = URL_SAFE_NO_PAD.encode(&bytes[..len]);
                prop_assert_eq!(read_invitation(&input), Err(Invalid::Layout), "{}", len);
            }
            let mut longer = bytes;
            longer.extend(trailing);
            let input = URL_SAFE_NO_PAD.encode(&longer);
            prop_assert_eq!(read_invitation(&input), Err(Invalid::Layout));
        }

        #[test]
        fn a_missing_name_or_expiry_reads_as_none_and_any_other_expiry_as_given(
            mut fields in valid_fields(),
            random_expiry in 1u32..=u32::MAX,
        ) {
            fields.name.clear();
            fields.expires_at = 0;
            let invite = read_invitation(&fields.text()).unwrap();
            prop_assert_eq!((invite.name, invite.expires_at), (None, None));
            for expires_at in [1, u32::MAX, random_expiry] {
                fields.expires_at = expires_at;
                let invite = read_invitation(&fields.text()).unwrap();
                prop_assert_eq!(invite.expires_at, Some(expires_at.into()));
            }
        }

        #[test]
        fn only_unpadded_base64url_is_read(mut fields in valid_fields()) {
            // Padding appears only when the length is not a multiple of three.
            if fields.encode().len().is_multiple_of(3) {
                fields.name.push(b'a');
                if fields.name.len() > MAX_NAME {
                    fields.name.truncate(MAX_NAME - 1);
                }
            }
            let bytes = fields.encode();
            prop_assert_ne!(bytes.len() % 3, 0);
            let unpadded = URL_SAFE_NO_PAD.encode(&bytes);
            prop_assert!(read_invitation(&unpadded).is_ok());
            for padded in [STANDARD.encode(&bytes), URL_SAFE.encode(&bytes)] {
                prop_assert_eq!(read_invitation(&padded), Err(Invalid::Base64), "{}", padded);
            }
            // The standard alphabet's `+` and `/` stand where base64url has `-` and `_`.
            if unpadded.contains(['-', '_']) {
                let standard = STANDARD_NO_PAD.encode(&bytes);
                prop_assert_eq!(read_invitation(&standard), Err(Invalid::Base64));
            }
            // Bits past the last whole byte must be zero.
            let last = *unpadded.as_bytes().last().unwrap();
            let index = BASE64URL.iter().position(|&c| c == last).unwrap();
            let unused_bits = if bytes.len() % 3 == 1 { 0b1111 } else { 0b11 };
            let mut noncanonical = unpadded;
            noncanonical.pop();
            noncanonical.push(BASE64URL[index | unused_bits] as char);
            prop_assert_eq!(read_invitation(&noncanonical), Err(Invalid::Base64));
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(20))]

        #[test]
        fn each_broken_constraint_is_refused_by_its_check(
            base in valid_fields(),
            later_version in 3u8..=u8::MAX,
            relay_corrupt_at in any::<usize>(),
            long_name in prop::collection::vec(prop::sample::select(NAME_ALPHABET), MAX_NAME + 1..=MAX_NAME + 1),
        ) {
            let input = ViolationInputs {
                later_version,
                relay_corrupt_at,
                long_name,
            };
            for (label, expected, break_it) in violations() {
                let mut fields = base.clone();
                break_it(&mut fields, &input);
                prop_assert_eq!(
                    read_invitation(&fields.text()).map(|_| ()),
                    Err(expected),
                    "{}: {:?}",
                    label,
                    fields
                );
            }
        }

        #[test]
        fn oversized_links_are_refused_before_decoding(fields in valid_fields()) {
            let short = fields.text();
            // Characters that are not base64 at all, so only the length check can
            // tell the two sides of the limit apart.
            for len in MAX_INVITATION - 8..MAX_INVITATION + 8 {
                let input = format!("{short}{}", "!".repeat(len - short.len()));
                let expected = if len > MAX_INVITATION {
                    Invalid::TooLong
                } else {
                    Invalid::Base64
                };
                prop_assert_eq!(read_invitation(&input), Err(expected), "{}", len);
            }
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(100))]

        #[test]
        fn a_length_that_runs_past_the_end_breaks_the_layout(
            (fields, relay_len, name_len) in length_past_end_case(),
        ) {
            let mut bytes = fields.encode();
            // The relay's length sits after the version, id, code, and expiry.
            let at = 1 + 32 + 32 + 4;
            bytes[at..at + 2].copy_from_slice(&relay_len.to_be_bytes());
            let input = URL_SAFE_NO_PAD.encode(&bytes);
            prop_assert_eq!(read_invitation(&input), Err(Invalid::Layout), "{}", relay_len);

            let mut bytes = fields.encode();
            let at = bytes.len() - fields.name.len() - 1;
            bytes[at] = name_len;
            let input = URL_SAFE_NO_PAD.encode(&bytes);
            prop_assert_eq!(read_invitation(&input), Err(Invalid::Layout), "{}", name_len);
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(2000))]

        #[test]
        fn random_and_mutated_links_never_yield_a_malformed_invitation(
            input in mutated_link_input(),
        ) {
            if let Ok(invite) = read_invitation(&input) {
                assert_well_formed(&invite, &input);
                // Whatever decodes reads back as the bytes it came from.
                let bytes = URL_SAFE_NO_PAD.decode(&input).unwrap();
                prop_assert_eq!(bytes[0], INVITATION_VERSION);
                prop_assert_eq!(invite.endpoint_id.as_bytes(), &bytes[1..33]);
                prop_assert_eq!(
                    URL_SAFE_NO_PAD.decode(&invite.code).unwrap(),
                    &bytes[33..65]
                );
                let name = invite.name.as_deref().unwrap_or("").as_bytes();
                prop_assert!(bytes.ends_with(name), "{input}");
                prop_assert_eq!(bytes[bytes.len() - name.len() - 1] as usize, name.len());
            }
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(200))]

        #[test]
        fn saved_hosts_need_version_one_and_an_https_relay_origin(
            endpoint_id in endpoint_id(),
            relay_url in relay(),
            bad_version in 2u8..=u8::MAX,
            edit in byte_edit(),
        ) {
            let host = Host {
                v: 1,
                endpoint_id,
                relay: parse_relay(&relay_url).unwrap(),
            };
            let json = serde_json::to_value(&host).unwrap();
            prop_assert_eq!(read_host(&json.to_string()), Ok(host));
            let mut changed = json.clone();
            changed["v"] = json!(bad_version);
            prop_assert_eq!(read_host(&changed.to_string()), Err(Invalid::Version));
            let mut changed = json.clone();
            changed["v"] = json!(0);
            prop_assert_eq!(read_host(&changed.to_string()), Err(Invalid::Version));
            for relay in [
                "http://relay.example/",
                "https://relay.example/path/",
                "https://relay.example/?q",
                "https://relay.example/#f",
                "https://user@relay.example/",
            ] {
                let mut changed = json.clone();
                changed["relay"] = json!(relay);
                prop_assert_eq!(
                    read_host(&changed.to_string()),
                    Err(Invalid::Relay),
                    "{}",
                    relay
                );
            }
            for key in ["v", "endpoint_id", "relay"] {
                let mut changed = json.clone();
                changed.as_object_mut().unwrap().remove(key);
                prop_assert_eq!(read_host(&changed.to_string()), Err(Invalid::Layout));
            }
            let mut text = json.to_string().into_bytes();
            edit.apply(&mut text);
            if let Ok(host) = read_host(&String::from_utf8_lossy(&text)) {
                prop_assert_eq!(host.v, 1);
                prop_assert!(parse_relay(&host.relay.to_string()).is_ok());
            }
        }
    }

    #[test]
    fn invalid_base64_examples_are_refused() {
        assert_eq!(read_invitation("not base64!"), Err(Invalid::Base64));
        assert_eq!(read_invitation("A"), Err(Invalid::Base64));
    }

    #[test]
    fn the_shared_fixture_decodes_as_the_writers_encode_it() {
        let fixture: Value = serde_json::from_str(FIXTURE).expect("fixture is JSON");
        let valid = fixture["valid"].as_array().expect("valid");
        assert_ne!(valid.len(), 0);
        for case in valid {
            let input = case["invitation"].as_str().unwrap();
            let invite = read_invitation(input).unwrap_or_else(|error| panic!("{error:?}: {case}"));
            assert_eq!(
                invite.endpoint_id.to_string(),
                case["endpoint_id"].as_str().unwrap()
            );
            assert_eq!(invite.code, case["code"].as_str().unwrap());
            // An internationalized relay reads back as its A-label spelling.
            let relay = case["relay"].as_str().unwrap();
            assert_eq!(invite.relay, parse_relay(relay).unwrap(), "{case}");
            assert_eq!(invite.name.as_deref(), case["name"].as_str(), "{case}");
            assert_eq!(invite.expires_at, case["expires_at"].as_u64(), "{case}");
            assert_well_formed(&invite, input);
        }
        let invalid = fixture["invalid"].as_array().expect("invalid");
        assert_ne!(invalid.len(), 0);
        for case in invalid {
            let expected = match case["reason"].as_str().unwrap() {
                "too_long" => Invalid::TooLong,
                "base64" => Invalid::Base64,
                "layout" => Invalid::Layout,
                "version" => Invalid::Version,
                "endpoint_id" => Invalid::EndpointId,
                "relay" => Invalid::Relay,
                "name" => Invalid::Name,
                other => panic!("unknown reason {other}"),
            };
            let input = case["invitation"].as_str().unwrap();
            assert_eq!(read_invitation(input), Err(expected), "{}", case["about"]);
        }
    }

    #[test]
    fn each_grant_maps_to_its_refusal() {
        use Grant::*;
        for pairing in [true, false] {
            assert_eq!(refusal(Accepted, pairing), None);
            assert_eq!(refusal(Unavailable, pairing), None);
        }
        assert_eq!(refusal(Denied, true), Some(Refusal::InvitationDenied));
        assert_eq!(refusal(InvitationUsed, true), Some(Refusal::InvitationUsed));
        assert_eq!(refusal(Denied, false), Some(Refusal::GrantDenied));
        assert_eq!(refusal(InvitationUsed, false), Some(Refusal::GrantDenied));
    }

    #[test]
    fn grants_keep_their_wire_names() {
        for (grant, wire) in [
            (Grant::Accepted, "\"accepted\""),
            (Grant::Denied, "\"denied\""),
            (Grant::Unavailable, "\"unavailable\""),
            (Grant::InvitationUsed, "\"invitation_used\""),
        ] {
            assert_eq!(serde_json::to_string(&grant).unwrap(), wire);
            assert_eq!(serde_json::from_str::<Grant>(wire).unwrap(), grant);
        }
    }
}
