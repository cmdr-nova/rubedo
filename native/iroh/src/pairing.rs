//! Pairing data the browser binding reads: the invitation link, the saved
//! host record, and the companion's grant. These checks decide what the
//! browser trusts, so they are kept free of JavaScript types and compiled on
//! every target, where `cargo test` covers them.

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use iroh::{EndpointId, RelayUrl};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{Grant, parse_relay};

/// The longest encoded invitation the decoder reads.
pub const MAX_INVITATION: usize = 4096;
pub const CODE_LENGTH: usize = 43;
pub const MAX_NAME: usize = 32;
/// The largest expiry, in Unix seconds, that a JavaScript `Date` can hold.
pub const MAX_EXPIRES_AT: u64 = 8_640_000_000_000;

/// Why pairing data was refused. The browser reports every case the same way;
/// the variants exist so tests can tell which check refused an input.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
    TooLong,
    Base64,
    Json,
    Version,
    EndpointId,
    Code,
    Relay,
    Name,
    ExpiresAt,
}

/// A decoded invitation link. The name and expiry are optional, but a link
/// that carries either one carries it valid: no producer writes a bad one, so
/// a bad one means the link was altered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Invitation {
    pub endpoint_id: EndpointId,
    pub relay: RelayUrl,
    pub code: String,
    pub name: Option<String>,
    pub expires_at: Option<u64>,
}

impl Invitation {
    /// The record the page saves to reconnect after pairing.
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
    pub fn validate(&self) -> Result<(), Invalid> {
        if self.v != 1 {
            return Err(Invalid::Version);
        }
        parse_relay(&self.relay.to_string()).map_err(|_| Invalid::Relay)?;
        Ok(())
    }
}

/// Reads a saved host record.
pub fn read_host(json: &str) -> Result<Host, Invalid> {
    let host: Host = serde_json::from_str(json).map_err(|_| Invalid::Json)?;
    host.validate()?;
    Ok(host)
}

#[derive(Deserialize)]
struct InvitationJson {
    v: u8,
    endpoint_id: String,
    relay: String,
    code: String,
    #[serde(default, deserialize_with = "present")]
    name: Option<Value>,
    #[serde(default, deserialize_with = "present")]
    expires_at: Option<Value>,
}

/// Reads a field that is present, so an explicit `null` is told apart from an
/// absent field; `Option`'s own deserializer reads both as `None`.
fn present<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Option<Value>, D::Error> {
    Value::deserialize(deserializer).map(Some)
}

/// Decodes the base64url JSON in a `#pair=` link.
pub fn read_invitation(text: &str) -> Result<Invitation, Invalid> {
    if text.len() > MAX_INVITATION {
        return Err(Invalid::TooLong);
    }
    let bytes = URL_SAFE_NO_PAD.decode(text).map_err(|_| Invalid::Base64)?;
    let invite: InvitationJson = serde_json::from_slice(&bytes).map_err(|_| Invalid::Json)?;
    if invite.v != 1 {
        return Err(Invalid::Version);
    }
    let endpoint_id: EndpointId = invite
        .endpoint_id
        .parse()
        .map_err(|_| Invalid::EndpointId)?;
    // The parser also takes base32 and uppercase hex; only one spelling names
    // a daemon.
    if invite.endpoint_id != endpoint_id.to_string() {
        return Err(Invalid::EndpointId);
    }
    if !valid_code(&invite.code) {
        return Err(Invalid::Code);
    }
    let relay = parse_relay(&invite.relay).map_err(|_| Invalid::Relay)?;
    // The producers leave out a missing name or expiry and never write null.
    let name = match invite.name {
        None => None,
        Some(Value::String(name)) if valid_name(&name) => Some(name),
        Some(_) => return Err(Invalid::Name),
    };
    let expires_at = match invite.expires_at {
        None => None,
        Some(value) => Some(
            value
                .as_u64()
                .filter(|seconds| (1..=MAX_EXPIRES_AT).contains(seconds))
                .ok_or(Invalid::ExpiresAt)?,
        ),
    };
    Ok(Invitation {
        endpoint_id,
        relay,
        code: invite.code,
        name,
        expires_at,
    })
}

pub fn valid_code(code: &str) -> bool {
    code.len() == CODE_LENGTH
        && code
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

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
pub fn refusal(grant: Grant, pairing: bool) -> Option<Refusal> {
    match (grant, pairing) {
        (Grant::Accepted | Grant::Unavailable, _) => None,
        (Grant::Denied, true) => Some(Refusal::InvitationDenied),
        (Grant::InvitationUsed, true) => Some(Refusal::InvitationUsed),
        (Grant::Denied | Grant::InvitationUsed, false) => Some(Refusal::GrantDenied),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        DEFAULT_RELAY,
        testgen::{self, Rng},
    };
    use base64::engine::general_purpose::{STANDARD, URL_SAFE};
    use iroh::SecretKey;
    use serde_json::{Map, json};

    const CODE_ALPHABET: &[u8] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const NAME_ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-";

    fn endpoint(rng: &mut Rng) -> EndpointId {
        SecretKey::from_bytes(&rng.array()).public()
    }

    fn relay(rng: &mut Rng) -> String {
        let host = rng
            .pick(&[
                "use1-1.relay.n0.iroh.link",
                "relay.example",
                "r.example.com",
                "10.0.0.1",
                "[::1]",
                "[2001:db8::7]",
                "xn--caf-dma.example",
                "a1.b2.example",
            ])
            .to_string();
        let port = match rng.below(3) {
            0 => String::new(),
            1 => ":443".into(),
            _ => format!(":{}", rng.between(1, 65535)),
        };
        let slash = if rng.chance(1, 2) { "/" } else { "" };
        format!("https://{host}{port}{slash}")
    }

    /// The fields of a valid invitation, as the daemon writes them.
    fn valid_fields(rng: &mut Rng) -> Map<String, Value> {
        let mut fields = Map::new();
        fields.insert("v".into(), json!(1));
        fields.insert("endpoint_id".into(), json!(endpoint(rng).to_string()));
        fields.insert("relay".into(), json!(relay(rng)));
        fields.insert(
            "code".into(),
            json!(rng.string_from(CODE_ALPHABET, CODE_LENGTH)),
        );
        if rng.chance(1, 2) {
            let len = rng.between(1, MAX_NAME as u64) as usize;
            fields.insert("name".into(), json!(rng.string_from(NAME_ALPHABET, len)));
        }
        if rng.chance(1, 2) {
            fields.insert("expires_at".into(), json!(rng.between(1, MAX_EXPIRES_AT)));
        }
        fields
    }

    fn encode(fields: &Map<String, Value>) -> String {
        URL_SAFE_NO_PAD.encode(serde_json::to_vec(fields).unwrap())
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
        assert!(valid_code(&invite.code), "{input}");
        assert_eq!(invite.code.len(), CODE_LENGTH, "{input}");
        let relay = &*invite.relay;
        assert_eq!(relay.scheme(), "https", "{input}");
        assert!(relay.has_host(), "{input}");
        assert!(relay.username().is_empty() && relay.password().is_none());
        assert_eq!(relay.path(), "/", "{input}");
        assert!(relay.query().is_none() && relay.fragment().is_none());
        if let Some(name) = &invite.name {
            assert!((1..=MAX_NAME).contains(&name.len()), "{input}");
            assert!(
                name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'),
                "{input}"
            );
        }
        if let Some(expires_at) = invite.expires_at {
            assert!((1..=MAX_EXPIRES_AT).contains(&expires_at), "{input}");
        }
        // The saved host is accepted when the page reconnects.
        let host = serde_json::to_string(&invite.host()).unwrap();
        assert_eq!(read_host(&host), Ok(invite.host()), "{input}");
    }

    #[test]
    fn valid_invitations_decode_to_their_fields() {
        testgen::run("valid_invitations_decode_to_their_fields", 500, |rng| {
            let fields = valid_fields(rng);
            let input = encode(&fields);
            let invite = read_invitation(&input).unwrap_or_else(|error| {
                panic!("{error:?} for {fields:?}");
            });
            let text = |key: &str| fields[key].as_str().unwrap().to_owned();
            assert_eq!(invite.endpoint_id.to_string(), text("endpoint_id"));
            assert_eq!(invite.relay, parse_relay(&text("relay")).unwrap());
            assert_eq!(invite.code, text("code"));
            assert_eq!(
                invite.name.as_deref(),
                fields.get("name").and_then(Value::as_str)
            );
            assert_eq!(
                invite.expires_at,
                fields.get("expires_at").and_then(Value::as_u64)
            );
            assert_well_formed(&invite, &input);
        });
    }

    /// One field change that breaks exactly one constraint, and the check that
    /// must refuse it.
    fn violations() -> Vec<(&'static str, Invalid, fn(&mut Map<String, Value>, &mut Rng))> {
        fn set(fields: &mut Map<String, Value>, key: &str, value: Value) {
            fields.insert(key.into(), value);
        }
        fn code_char(fields: &mut Map<String, Value>, rng: &mut Rng, bad: char) {
            let mut code: Vec<char> = fields["code"].as_str().unwrap().chars().collect();
            let at = rng.below(code.len());
            code[at] = bad;
            set(fields, "code", json!(code.into_iter().collect::<String>()));
        }
        vec![
            ("version 0", Invalid::Version, |f, _| set(f, "v", json!(0))),
            ("version 2", Invalid::Version, |f, _| set(f, "v", json!(2))),
            ("version text", Invalid::Json, |f, _| {
                set(f, "v", json!("1"))
            }),
            ("version 257", Invalid::Json, |f, _| set(f, "v", json!(257))),
            ("version 1.0", Invalid::Json, |f, _| set(f, "v", json!(1.0))),
            ("no version", Invalid::Json, |f, _| {
                f.remove("v");
            }),
            ("uppercase endpoint", Invalid::EndpointId, |f, _| {
                let id = f["endpoint_id"].as_str().unwrap().to_ascii_uppercase();
                set(f, "endpoint_id", json!(id));
            }),
            ("base32 endpoint", Invalid::EndpointId, |f, _| {
                // The key parser reads base32 too, as the same key.
                let id: EndpointId = f["endpoint_id"].as_str().unwrap().parse().unwrap();
                set(f, "endpoint_id", json!(base32(id.as_bytes())));
            }),
            ("short endpoint", Invalid::EndpointId, |f, _| {
                let id = f["endpoint_id"].as_str().unwrap()[..62].to_owned();
                set(f, "endpoint_id", json!(id));
            }),
            ("long endpoint", Invalid::EndpointId, |f, _| {
                let id = format!("{}00", f["endpoint_id"].as_str().unwrap());
                set(f, "endpoint_id", json!(id));
            }),
            ("padded endpoint", Invalid::EndpointId, |f, _| {
                let id = format!(" {}", f["endpoint_id"].as_str().unwrap());
                set(f, "endpoint_id", json!(id));
            }),
            ("endpoint off the curve", Invalid::EndpointId, |f, _| {
                set(f, "endpoint_id", json!(hex(&off_curve())));
            }),
            ("no endpoint", Invalid::Json, |f, _| {
                f.remove("endpoint_id");
            }),
            ("numeric endpoint", Invalid::Json, |f, _| {
                set(f, "endpoint_id", json!(7))
            }),
            ("code of 42", Invalid::Code, |f, _| {
                let code = f["code"].as_str().unwrap()[..42].to_owned();
                set(f, "code", json!(code));
            }),
            ("code of 44", Invalid::Code, |f, _| {
                let code = format!("{}A", f["code"].as_str().unwrap());
                set(f, "code", json!(code));
            }),
            ("code with +", Invalid::Code, |f, r| code_char(f, r, '+')),
            ("code with /", Invalid::Code, |f, r| code_char(f, r, '/')),
            ("code with =", Invalid::Code, |f, r| code_char(f, r, '=')),
            ("code with .", Invalid::Code, |f, r| code_char(f, r, '.')),
            ("code with space", Invalid::Code, |f, r| {
                code_char(f, r, ' ')
            }),
            ("code with NUL", Invalid::Code, |f, r| code_char(f, r, '\0')),
            ("code with é", Invalid::Code, |f, r| {
                // Replaces two characters so the byte length stays 43.
                let mut code = f["code"].as_str().unwrap()[..41].to_owned();
                code.insert(r.below(42), 'é');
                set(f, "code", json!(code));
            }),
            ("no code", Invalid::Json, |f, _| {
                f.remove("code");
            }),
            ("relay http", Invalid::Relay, |f, _| {
                set(f, "relay", json!("http://relay.example/"))
            }),
            ("relay wss", Invalid::Relay, |f, _| {
                set(f, "relay", json!("wss://relay.example/"))
            }),
            ("relay path", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://relay.example/relay"))
            }),
            ("relay query", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://relay.example/?a=1"))
            }),
            ("relay empty query", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://relay.example/?"))
            }),
            ("relay fragment", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://relay.example/#a"))
            }),
            ("relay user", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://user@relay.example/"))
            }),
            ("relay password", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://:pw@relay.example/"))
            }),
            ("relay port 65536", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://relay.example:65536/"))
            }),
            ("relay port text", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://relay.example:https/"))
            }),
            ("relay octet 256", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https://10.0.0.256/"))
            }),
            ("relay without host", Invalid::Relay, |f, _| {
                set(f, "relay", json!("https:///"))
            }),
            ("relay not a URL", Invalid::Relay, |f, _| {
                set(f, "relay", json!("relay.example"))
            }),
            ("no relay", Invalid::Json, |f, _| {
                f.remove("relay");
            }),
            ("name of 33", Invalid::Name, |f, r| {
                set(f, "name", json!(r.string_from(NAME_ALPHABET, MAX_NAME + 1)))
            }),
            ("expiry 0", Invalid::ExpiresAt, |f, _| {
                set(f, "expires_at", json!(0))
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

    /// RFC 4648 base32 without padding.
    fn base32(bytes: &[u8]) -> String {
        const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
        let mut out = String::new();
        let (mut buffer, mut bits) = (0u32, 0);
        for &byte in bytes {
            buffer = (buffer << 8) | u32::from(byte);
            bits += 8;
            while bits >= 5 {
                bits -= 5;
                out.push(ALPHABET[(buffer >> bits) as usize & 31] as char);
            }
        }
        if bits > 0 {
            out.push(ALPHABET[(buffer << (5 - bits)) as usize & 31] as char);
        }
        out
    }

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    #[test]
    fn each_broken_constraint_is_refused_by_its_check() {
        testgen::run(
            "each_broken_constraint_is_refused_by_its_check",
            20,
            |rng| {
                for (label, expected, break_it) in violations() {
                    let mut fields = valid_fields(rng);
                    break_it(&mut fields, rng);
                    let input = encode(&fields);
                    assert_eq!(
                        read_invitation(&input).map(|_| ()),
                        Err(expected),
                        "{label}: {fields:?}"
                    );
                }
            },
        );
    }

    #[test]
    fn a_present_name_or_expiry_that_fails_its_check_refuses_the_link() {
        let names = [
            json!(""),
            json!("a".repeat(MAX_NAME + 1)),
            json!("my.host"),
            json!("my_host"),
            json!("my host"),
            json!("café"),
            json!("host\n"),
            json!(7),
            json!(["host"]),
            json!(null),
        ];
        let expiries = [
            json!(0),
            json!(-1),
            json!(1.5),
            json!(MAX_EXPIRES_AT + 1),
            json!("1700000000"),
            json!(null),
            json!(true),
        ];
        testgen::run(
            "a_present_name_or_expiry_that_fails_its_check_refuses_the_link",
            20,
            |rng| {
                for name in &names {
                    let mut fields = valid_fields(rng);
                    fields.insert("name".into(), name.clone());
                    let result = read_invitation(&encode(&fields));
                    assert_eq!(result, Err(Invalid::Name), "{name}");
                }
                for expires_at in &expiries {
                    let mut fields = valid_fields(rng);
                    fields.insert("expires_at".into(), expires_at.clone());
                    let result = read_invitation(&encode(&fields));
                    assert_eq!(result, Err(Invalid::ExpiresAt), "{expires_at}");
                }
                // Leaving either out is still a valid link.
                let mut fields = valid_fields(rng);
                fields.remove("name");
                fields.remove("expires_at");
                let invite = read_invitation(&encode(&fields)).unwrap();
                assert_eq!((invite.name, invite.expires_at), (None, None));
            },
        );
    }

    #[test]
    fn only_unpadded_base64url_json_is_read() {
        testgen::run("only_unpadded_base64url_json_is_read", 50, |rng| {
            let fields = valid_fields(rng);
            let mut json = serde_json::to_vec(&fields).unwrap();
            // Padding appears only when the length is not a multiple of three.
            if json.len() % 3 == 0 {
                json.push(b' ');
            }
            assert!(read_invitation(&URL_SAFE_NO_PAD.encode(&json)).is_ok());
            for padded in [STANDARD.encode(&json), URL_SAFE.encode(&json)] {
                assert_eq!(read_invitation(&padded), Err(Invalid::Base64), "{padded}");
            }
            // The standard alphabet's `+` and `/` stand where base64url has `-` and `_`.
            let unpadded = URL_SAFE_NO_PAD.encode(&json);
            if unpadded.contains(['-', '_']) {
                let standard = unpadded.replace('-', "+").replace('_', "/");
                assert_eq!(read_invitation(&standard), Err(Invalid::Base64));
            }
            // Bits past the last whole byte must be zero.
            let last = unpadded.chars().last().unwrap();
            let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
            let index = alphabet.find(last).unwrap();
            let unused_bits = if json.len() % 3 == 1 { 0b1111 } else { 0b11 };
            let loose = alphabet.as_bytes()[index | unused_bits] as char;
            let mut noncanonical = unpadded.clone();
            noncanonical.pop();
            noncanonical.push(loose);
            assert_eq!(read_invitation(&noncanonical), Err(Invalid::Base64));
        });
        for json in [
            b"not json".as_slice(),
            b"[]",
            b"null",
            b"{\"v\":1}",
            b"\xff\xfe",
        ] {
            assert_eq!(
                read_invitation(&URL_SAFE_NO_PAD.encode(json)),
                Err(Invalid::Json)
            );
        }
        assert_eq!(read_invitation("not base64!"), Err(Invalid::Base64));
        assert_eq!(read_invitation("A"), Err(Invalid::Base64));
    }

    #[test]
    fn oversized_links_are_refused_before_decoding() {
        let mut rng = Rng::new(testgen::seed("oversized", 0));
        let mut fields = valid_fields(&mut rng);
        let short = encode(&fields);
        // Pad an unknown field so the encoding lands on each side of the limit.
        let pad = (MAX_INVITATION - short.len()) * 3 / 4;
        for extra in pad.saturating_sub(8)..pad + 8 {
            fields.insert("x".into(), json!("a".repeat(extra)));
            let input = encode(&fields);
            let result = read_invitation(&input);
            if input.len() > MAX_INVITATION {
                assert_eq!(result, Err(Invalid::TooLong), "{}", input.len());
            } else {
                assert!(result.is_ok(), "{}", input.len());
            }
        }
    }

    #[test]
    fn random_and_mutated_links_never_yield_a_malformed_invitation() {
        let mut decoded = 0;
        testgen::run(
            "random_and_mutated_links_never_yield_a_malformed_invitation",
            4000,
            |rng| {
                let input = match rng.below(5) {
                    // Random base64url text.
                    0 => {
                        let len = rng.below(200);
                        rng.string_from(CODE_ALPHABET, len)
                    }
                    // Random bytes, mostly not UTF-8 safe as text.
                    1 => {
                        let len = rng.below(100);
                        String::from_utf8_lossy(&rng.bytes(len)).into_owned()
                    }
                    // A mutated encoding.
                    2 => {
                        let mut text = encode(&valid_fields(rng)).into_bytes();
                        for _ in 0..rng.between(1, 3) {
                            rng.mutate(&mut text);
                        }
                        String::from_utf8_lossy(&text).into_owned()
                    }
                    // A valid encoding of mutated JSON.
                    3 => {
                        let mut json = serde_json::to_vec(&valid_fields(rng)).unwrap();
                        rng.mutate(&mut json);
                        URL_SAFE_NO_PAD.encode(json)
                    }
                    // Valid JSON with one field replaced or mutated as text.
                    _ => {
                        let mut fields = valid_fields(rng);
                        let key =
                            *rng.pick(&["v", "endpoint_id", "relay", "code", "name", "expires_at"]);
                        let value = match (fields.get(key), rng.below(3)) {
                            (Some(Value::String(text)), 0) => {
                                let mut bytes = text.clone().into_bytes();
                                rng.mutate(&mut bytes);
                                json!(String::from_utf8_lossy(&bytes))
                            }
                            (_, 1) => json!(rng.text(50)),
                            _ => json!(rng.next() >> rng.below(64)),
                        };
                        fields.insert(key.into(), value);
                        encode(&fields)
                    }
                };
                if let Ok(invite) = read_invitation(&input) {
                    decoded += 1;
                    assert_well_formed(&invite, &input);
                    // A decoded link keeps every optional field it carried.
                    let json: Value =
                        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(&input).unwrap()).unwrap();
                    assert_eq!(
                        invite.name.map(Value::from).as_ref(),
                        json.get("name"),
                        "{input}"
                    );
                    assert_eq!(
                        invite.expires_at.map(Value::from).as_ref(),
                        json.get("expires_at"),
                        "{input}"
                    );
                }
            },
        );
        // The mutations must reach the checks after JSON decoding. A mutated
        // name or expiry refuses the link, so fewer cases decode than mutate.
        assert!(decoded > 150, "{decoded}");
    }

    #[test]
    fn saved_hosts_need_version_one_and_an_https_relay_origin() {
        testgen::run(
            "saved_hosts_need_version_one_and_an_https_relay_origin",
            200,
            |rng| {
                let host = Host {
                    v: 1,
                    endpoint_id: endpoint(rng),
                    relay: parse_relay(&relay(rng)).unwrap(),
                };
                let json = serde_json::to_value(&host).unwrap();
                assert_eq!(read_host(&json.to_string()), Ok(host.clone()));
                let mut changed = json.clone();
                changed["v"] = json!(rng.between(2, 255));
                assert_eq!(read_host(&changed.to_string()), Err(Invalid::Version));
                let mut changed = json.clone();
                changed["v"] = json!(0);
                assert_eq!(read_host(&changed.to_string()), Err(Invalid::Version));
                for relay in [
                    "http://relay.example/",
                    "https://relay.example/path/",
                    "https://relay.example/?q",
                    "https://relay.example/#f",
                    "https://user@relay.example/",
                ] {
                    let mut changed = json.clone();
                    changed["relay"] = json!(relay);
                    assert_eq!(
                        read_host(&changed.to_string()),
                        Err(Invalid::Relay),
                        "{relay}"
                    );
                }
                for key in ["v", "endpoint_id", "relay"] {
                    let mut changed = json.clone();
                    changed.as_object_mut().unwrap().remove(key);
                    assert_eq!(read_host(&changed.to_string()), Err(Invalid::Json));
                }
                let mut text = json.to_string().into_bytes();
                rng.mutate(&mut text);
                if let Ok(host) = read_host(&String::from_utf8_lossy(&text)) {
                    assert_eq!(host.v, 1);
                    assert!(parse_relay(&host.relay.to_string()).is_ok());
                }
            },
        );
    }

    #[test]
    fn the_default_relay_is_a_valid_relay() {
        assert!(parse_relay(DEFAULT_RELAY).is_ok());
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
