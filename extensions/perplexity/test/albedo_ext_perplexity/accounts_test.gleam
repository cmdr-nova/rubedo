import albedo_ext_perplexity/accounts
import gleam/list

pub fn discovery_uses_the_first_eligible_saved_key_test() -> Nil {
  list.each(
    [
      #("", "endpoint-a"),
      #("https://b.invalid", "endpoint-b"),
      #("https://other.invalid", "any-endpoint"),
    ],
    fn(example) {
      let #(endpoint, expected) = example
      assert accounts.discovery_key("test/fixtures/discovery", endpoint)
        == Ok(expected)
    },
  )
}
