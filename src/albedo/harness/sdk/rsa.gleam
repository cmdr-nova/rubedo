//// RSA signatures for signed JWTs and similar assertions.

/// Signs `message` with RS256 (RSASSA-PKCS1-v1_5 over SHA-256) using the one
/// unencrypted RSA private key in `private_key_pem`, either a PKCS1
/// `BEGIN RSA PRIVATE KEY` or a PKCS8 `BEGIN PRIVATE KEY` block. Fails when
/// the PEM does not hold exactly one such key.
@external(erlang, "albedo_sdk_rsa", "sign_rs256")
pub fn sign_rs256(
  private_key_pem private_key_pem: BitArray,
  message message: BitArray,
) -> Result(BitArray, Nil)
