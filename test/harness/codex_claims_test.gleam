//// Codex reads the account, user, email and plan of each sign-in from its
//// access and ID tokens, and an account whose identity reads differently
//// after an upgrade is a different account. These pin the claims to what the
//// daemon read before, on well-formed and malformed tokens alike.

import albedo/harness/extensions/codex/accounts
import gleam/bit_array
import gleam/list

pub fn claims_match_the_recorded_readings_test() -> Nil {
  let cases = [
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIiwiY2hhdGdwdF9hY2NvdW50X3VzZXJfaWQiOiJ1c2VyLTEiLCJjaGF0Z3B0X3BsYW5fdHlwZSI6InBsdXMifSwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9wcm9maWxlIjp7ImVtYWlsIjoiQW5hQEV4YW1wbGUuQ09NIn19.s",
      #("acct-1", "user-1", "ana@example.com", "plus"),
    ),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIn0sImh0dHBzOi8vYXBpLm9wZW5haS5jb20vcHJvZmlsZSI6eyJlbWFpbCI6IkFuYUBFeGFtcGxlLkNPTSIsIngiOiIifX0=.s",
      #("acct-1", "", "ana@example.com", ""),
    ),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0_In0sImh0dHBzOi8vYXBpLm9wZW5haS5jb20vcHJvZmlsZSI6eyJlbWFpbCI6ImE-YkBjIn19.s",
      #("acct-?", "", "a>b@c", ""),
    ),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIiwiY2hhdGdwdF9hY2NvdW50X3VzZXJfaWQiOiJ1c2VyLTEiLCJjaGF0Z3B0X3BsYW5fdHlwZSI6InBsdXMifSwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9wcm9maWxlIjp7ImVtYWlsIjoiQW5hQEV4YW1wbGUuQ09NIn19",
      #("", "", "", ""),
    ),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIiwiY2hhdGdwdF9hY2NvdW50X3VzZXJfaWQiOiJ1c2VyLTEiLCJjaGF0Z3B0X3BsYW5fdHlwZSI6InBsdXMifSwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9wcm9maWxlIjp7ImVtYWlsIjoiQW5hQEV4YW1wbGUuQ09NIn19.s.x",
      #("", "", "", ""),
    ),
    #("h.!!!.s", #("", "", "", "")),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0/In0sImh0dHBzOi8vYXBpLm9wZW5haS5jb20vcHJvZmlsZSI6eyJlbWFpbCI6ImE+YkBjIn19.s",
      #("", "", "", ""),
    ),
    #("h.bm90IGpzb24.s", #("", "", "", "")),
    #("h.WzEsMl0.s", #("", "", "", "")),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOiJhY2N0IiwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9wcm9maWxlIjp7ImVtYWlsIjoiYUBiLmMifX0.s",
      #("", "", "", ""),
    ),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIiwiY2hhdGdwdF9hY2NvdW50X3VzZXJfaWQiOiJ1c2VyLTEiLCJjaGF0Z3B0X3BsYW5fdHlwZSI6InBsdXMifSwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9wcm9maWxlIjpbMV19.s",
      #("", "", "", ""),
    ),
    #(
      "h.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjo3LCJjaGF0Z3B0X2FjY291bnRfdXNlcl9pZCI6IiIsImNoYXRncHRfcGxhbl90eXBlIjpudWxsfSwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9wcm9maWxlIjp7ImVtYWlsIjpbIngiXX19.s",
      #("", "", "", ""),
    ),
    #("h.eyJzdWIiOiJ4In0.s", #("", "", "", "")),
  ]
  assert list.map(cases, fn(item) { #(item.0, accounts.claims(item.0)) })
    == cases
}

pub fn claims_ignore_only_base64_ascii_whitespace_test() -> Nil {
  list.each(["x", "xx"], fn(id) {
    let payload =
      bit_array.from_string(
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\""
        <> id
        <> "\"}}",
      )
      |> bit_array.base64_url_encode(False)
    list.each(["  ", "\t\n\r "], fn(space) {
      assert accounts.claims("h." <> payload <> space <> ".s")
        == #(id, "", "", "")
    })
    list.each(["\u{b}", "\u{c}"], fn(space) {
      assert accounts.claims("h." <> payload <> space <> ".s")
        == #("", "", "", "")
    })
  })
}
