// Private regular-file validation guards symlink and permissions attacks on MCP credentials.
import albedo/support/scratch
import albedo_ext_mcp/secrets
import gleam/dynamic
import gleeunit/should

fn secret(home: String, name: String) -> Result(dynamic.Dynamic, String) {
  secrets.server_at(home, name)
}

pub fn credentials_require_private_regular_file_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  secret(home, "docs") |> should.be_ok
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"mcp\":{\"docs\":{\"bearerToken\":\"never-log\"}}}",
    )
  scratch.chmod(home, "creds.json", 420)
  secret(home, "docs") |> should.be_error
  scratch.chmod(home, "creds.json", 384)
  secret(home, "docs") |> should.be_ok
  let _ = scratch.write(home, "replacement", "{}")
  scratch.replace_with_symlink(home, "replacement", "creds.json")
  secret(home, "docs") |> should.be_error
  scratch.cleanup(root)
}
