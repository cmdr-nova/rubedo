//// Fixed signing vectors catch canonical URI mistakes that a fake HTTP
//// provider cannot validate: encoded colons, ARN slashes, percent, plus,
//// UTF-8 bytes, path normalization and token-bearing credential scopes.
//// Fixtures use synthetic credentials, a fixed UTC date and no network.
//// All encoded and normalized path vectors were independently checked against
//// botocore SigV4Auth in the pinned Nix Python 3.11 test environment.

import albedo/harness/extensions/bedrock/sigv4
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const host = "bedrock-runtime.us-east-1.amazonaws.com"

const now = 1_700_000_000

const body = "{\"messages\":[]}"

fn authorization(headers: List(#(String, String))) -> String {
  let assert Ok(#(_, value)) =
    list.find(headers, fn(header) { header.0 == "authorization" })
  value
}

fn signed(
  path: String,
  token: option.Option(String),
) -> List(#(String, String)) {
  sigv4.headers_for_path(
    sigv4.Credentials("AKIATEST", "topsecret", token),
    "us-east-1",
    "bedrock",
    host,
    now,
    path,
    body,
  )
}

pub fn legacy_headers_keep_their_exact_messages_signature_test() -> Nil {
  assert sigv4.headers(
      sigv4.Credentials("AKIATEST", "topsecret", None),
      "us-east-1",
      "bedrock",
      host,
      now,
      body,
    )
    == signed("/anthropic/v1/messages", None)
  assert string.ends_with(
    authorization(signed("/anthropic/v1/messages", None)),
    "Signature=4fa74af7ecd341daabbbcb84b1b6e403634b68fe2e54c1c5d9f7bb020283c966",
  )
}

pub fn encoded_paths_match_independent_reference_signatures_test() -> Nil {
  let fixtures = [
    #(
      "/model/meta.llama3-2-90b-instruct-v1%3A0/converse-stream",
      "d2e3fcfd44d945a58bc4ca9bcecf0c7d851a248f8e96d4487e8a1b7f212f4a1f",
      "4e57d9f4f195634f690e38aaef5f9404727d5b7a9804a768d6696dea9122a9bf",
    ),
    #(
      "/model/arn%3Aaws%3Abedrock%3Aus-east-1%3A123456789012%3Ainference-profile%2Fus.meta.llama3-2-90b-instruct-v1%3A0/converse-stream",
      "b244a5326e1a581100718303a0dd26d0a81e3efad6107747e691bf5094214f00",
      "df70d96750218a56d4f7601f58f3edf6dd556fc9fab076e1f0f83107d8747e86",
    ),
    #(
      "/model/a%2Bb%25c%20%E7%8B%90/converse-stream",
      "29929e9f46cc0fa2d79dc7cac40b7af97c3e9c8854b074b9e0eb2a3ad71ee720",
      "1d1dfa4dcbf270b1738f299ca0b6322bca0b3496676c6cf89f9cd1b357607d67",
    ),
    #(
      "/model/a+b%c 狐/converse",
      "afe57f3c780d4f739fc06aefc522a525db9136b71d5ccb3af05ee6315851f747",
      "cbc5548bf64ce45a75fd20e39e7724a6608bc6b908314855970410618306ba68",
    ),
    #(
      "/model//x/./y/../z/converse-stream/",
      "a833102ba5b001fc40cafc397f43c4b5f4c42c10ad25be68bf7cd188b9a1386c",
      "8b34638175259935cdcbec6cfea6d2a8bbae4461a9f73d9270f7c5b32db2c6fe",
    ),
  ]
  list.each(fixtures, fn(fixture) {
    assert string.ends_with(
      authorization(signed(fixture.0, None)),
      "Signature=" <> fixture.1,
    )
    assert string.ends_with(
      authorization(signed(fixture.0, Some("session-token"))),
      "Signature=" <> fixture.2,
    )
  })
}

pub fn model_and_operation_changes_change_the_signature_only_test() -> Nil {
  let first = signed("/model/one%3A0/converse-stream", None)
  let model = signed("/model/two%3A0/converse-stream", None)
  let operation = signed("/model/one%3A0/converse", None)
  assert authorization(first) != authorization(model)
  assert authorization(first) != authorization(operation)
  assert list.filter(first, fn(header) { header.0 != "authorization" })
    == list.filter(model, fn(header) { header.0 != "authorization" })
}

pub fn canonical_path_double_encodes_percent_and_keeps_encoded_slash_distinct_test() -> Nil {
  assert authorization(signed("/model/a%2Fb/converse-stream", None))
    != authorization(signed("/model/a/b/converse-stream", None))
  assert authorization(signed("/model/a%3Ab/converse-stream", None))
    != authorization(signed("/model/a:b/converse-stream", None))
  assert authorization(signed("/model/a%2Bb/converse-stream", None))
    != authorization(signed("/model/a+b/converse-stream", None))
}

/// Cross-checked offline against botocore SigV4Auth with its pinned Nix
/// Python 3.11 environment, fixed `20231114T221320Z`, and synthetic creds.
pub fn escaped_paths_match_aws_sdk_authorization_test() -> Nil {
  let fixtures = [
    #(
      "/model/arn%3Aaws%3Abedrock%3Aus-east-1%3A123456789012%3Ainference-profile%2Fus.meta.llama3-2-90b-instruct-v1%3A0/converse-stream",
      "AWS4-HMAC-SHA256 Credential=AKIATEST/20231114/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=d4b0b4375a846e460d0601f6000e15a45a8452ee05d7b1e97a84693f605ce356",
    ),
    #(
      "/model/amazon.nova-pro-v1%3A0/converse-stream",
      "AWS4-HMAC-SHA256 Credential=AKIATEST/20231114/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=99aa8c251e9a4ba2702a2df990dc5930e11afa95d708911505c10f8722915478",
    ),
    #(
      "/model/test%2Bmodel%25name%F0%9F%A6%8A/converse-stream",
      "AWS4-HMAC-SHA256 Credential=AKIATEST/20231114/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=491d93d14ac5ab48978a4f78ce0005135466d7bd6baf0da717d8f1d1a51379d3",
    ),
    #(
      "/anthropic/v1/messages",
      "AWS4-HMAC-SHA256 Credential=AKIATEST/20231114/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=702ce3dd1f87b790c22b9bb7a27b569bc255bd6453679c47d5ec151e70b825bd",
    ),
  ]
  list.each(fixtures, fn(fixture) {
    assert authorization(signed(fixture.0, Some("token"))) == fixture.1
  })
}
