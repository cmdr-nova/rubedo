//// RS256 signatures are sent to token endpoints that verify them, so a wrong
//// byte only shows up against a live provider. RS256 with PKCS#1 v1.5
//// padding is deterministic, so these pin the bytes for one throwaway
//// 1024-bit test key, in both its PKCS1 and its PKCS8 PEM encoding.

import albedo_jwt
import gleam/bit_array
import gleam/json
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

/// A throwaway key generated for this test, as PKCS1.
const pkcs1 =
  "-----BEGIN RSA PRIVATE KEY-----\nMIICXAIBAAKBgQC9r2ZdH2LbmM+G/VEip+HXQPbPXj9rXNGSktsdPaSKLo7cz2yG\nUoiCqjfN8ctVyufDvBlQ+u7rW2jVgAQOY/IlZltFTlPTe5ErO4DouTlX7csKpm3O\n0mLO5ryakT7T1ccV51xIfz7SX/s9BpvWWelFAXm1emqOgAGSzfIpbA+M3QIDAQAB\nAoGAaE73BIiI7WdX38yXfG5DlAJGdvxF9b1CBc86LRdDzzURHL332Nmz9d6y905a\n2Z/N2WYrqcuD7OsEeDuAf4VYl2KMUJRLqvBShpuz7UzRq1q2yY6zxtEf1bDok9ev\nyZexlbqD88tcG0+/EBmrbWWB7HWXsWKY1SPuglANwGeRMEECQQD2vAvduFlNRfuc\n9i5KM0QVnVCkzS+lAV0oqxRj/FBdV5y6QHA3Q//5cY9AK8/Au8ItBqcOtrvl8w2C\nbehNbsTRAkEAxM7qcg/Qupqqp+v1tNYZjYjwivvauANswCXZSO4k8R8IAP3hZIPQ\nRxTLDqzziILJrPmEXR/qzgceAA57zHc6TQJAUVqVqwjC4TjHCu0dPDgFJf9V/NDu\n+cAmYGdwdLtYID7oHX1rwr04JJ5t9mG7wbfnAYOlB7P25o4qkSv+IbH5UQJAY/hf\nKrVR55ftHANF+ifPLw/icBbi0RocQbZ4Gw2tAjYrEKXlufMi9xhe1QORaURWQWE1\nlUBDO4ht+sVgqUne+QJBAJ1yuh0E+JITTncXL6kf/kfO5b1uV4N5fhONmpuq6Iyx\noqt7YDRFe+FJg2bjHg2c01ljUJI+b1PE29f24yeZ9HM=\n-----END RSA PRIVATE KEY-----\n"

/// The same key as PKCS8, the form Google service-account files use.
const pkcs8 =
  "-----BEGIN PRIVATE KEY-----\nMIICdgIBADANBgkqhkiG9w0BAQEFAASCAmAwggJcAgEAAoGBAL2vZl0fYtuYz4b9\nUSKn4ddA9s9eP2tc0ZKS2x09pIoujtzPbIZSiIKqN83xy1XK58O8GVD67utbaNWA\nBA5j8iVmW0VOU9N7kSs7gOi5OVftywqmbc7SYs7mvJqRPtPVxxXnXEh/PtJf+z0G\nm9ZZ6UUBebV6ao6AAZLN8ilsD4zdAgMBAAECgYBoTvcEiIjtZ1ffzJd8bkOUAkZ2\n/EX1vUIFzzotF0PPNREcvffY2bP13rL3TlrZn83ZZiupy4Ps6wR4O4B/hViXYoxQ\nlEuq8FKGm7PtTNGrWrbJjrPG0R/VsOiT16/Jl7GVuoPzy1wbT78QGattZYHsdZex\nYpjVI+6CUA3AZ5EwQQJBAPa8C924WU1F+5z2LkozRBWdUKTNL6UBXSirFGP8UF1X\nnLpAcDdD//lxj0Arz8C7wi0Gpw62u+XzDYJt6E1uxNECQQDEzupyD9C6mqqn6/W0\n1hmNiPCK+9q4A2zAJdlI7iTxHwgA/eFkg9BHFMsOrPOIgsms+YRdH+rOBx4ADnvM\ndzpNAkBRWpWrCMLhOMcK7R08OAUl/1X80O75wCZgZ3B0u1ggPugdfWvCvTgknm32\nYbvBt+cBg6UHs/bmjiqRK/4hsflRAkBj+F8qtVHnl+0cA0X6J88vD+JwFuLRGhxB\ntngbDa0CNisQpeW58yL3GF7VA5FpRFZBYTWVQEM7iG36xWCpSd75AkEAnXK6HQT4\nkhNOdxcvqR/+R87lvW5Xg3l+E42am6rojLGiq3tgNEV74UmDZuMeDZzTWWNQkj5v\nU8Tb1/bjJ5n0cw==\n-----END PRIVATE KEY-----\n"

const signature =
  "25C5AE2C5CAAFF6433F88D9F5A3AE90F77B82EE4E6018E60BD8766E27607EAF0C5D012CA1740B520D561D8A8FADE8981D1E833117823251CCEDAD978C567772111169E2AAB29FA03DF116B929266960220D1DECE5C3C1D351E3E3F3F7EE4504B54BC43ECAE50B04745A4A080A8FE96A39525FAEF622185E17BBCBF26149A7541"

pub fn signs_with_a_pkcs1_key_test() -> Nil {
  let assert Ok(bytes) =
    albedo_jwt.sign(bit_array.from_string(pkcs1), <<"header.claims">>)
  assert bit_array.base16_encode(bytes) == signature
}

pub fn signs_with_a_pkcs8_key_test() -> Nil {
  let assert Ok(bytes) =
    albedo_jwt.sign(bit_array.from_string(pkcs8), <<"header.claims">>)
  assert bit_array.base16_encode(bytes) == signature
}

pub fn rejects_a_malformed_key_test() -> Nil {
  let malformed =
    "-----BEGIN PRIVATE KEY-----\nkey\n-----END PRIVATE KEY-----\n"
  assert albedo_jwt.sign(bit_array.from_string(malformed), <<"m">>)
    == Error(albedo_jwt.InvalidKey)
  assert albedo_jwt.sign(<<>>, <<"m">>) == Error(albedo_jwt.InvalidKey)
  assert albedo_jwt.sign(bit_array.from_string(pkcs1 <> pkcs8), <<"m">>)
    == Error(albedo_jwt.InvalidKey)
}

pub fn a_token_is_its_header_claims_and_their_signature_test() -> Nil {
  let claims = json.object([#("iss", json.string("someone@example.com"))])
  let assert Ok(token) = albedo_jwt.rs256(claims:, private_key_pem: pkcs8)
  let assert [header, body, signature] = string.split(token, ".")
  assert header == "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9"
  assert bit_array.base64_url_decode(body)
    == Ok(<<"{\"iss\":\"someone@example.com\"}">>)
  let assert Ok(expected) =
    albedo_jwt.sign(
      private_key_pem: bit_array.from_string(pkcs1),
      message: bit_array.from_string(header <> "." <> body),
    )
  assert signature == bit_array.base64_url_encode(expected, False)
  assert albedo_jwt.rs256(claims:, private_key_pem: "")
    == Error(albedo_jwt.InvalidKey)
}
