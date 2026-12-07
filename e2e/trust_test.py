"""Model tools trust the roots the daemon does: the kernel's OpenSSL reads
a bundle without the roots harness/trust.gleam blocks, through SSL_CERT_FILE and
NIX_SSL_CERT_FILE, which Nix's OpenSSL reads first."""

import ast
import json
import unittest
from typing import Any

from harness import Albedo, Provider, Reply, python, text

PROBE = (
    "import os, ssl\n"
    "path = os.environ.get('SSL_CERT_FILE', '')\n"
    "names = {dict(n[0] for n in c['subject']).get('commonName')\n"
    "         for c in ssl.create_default_context().get_ca_certs()}\n"
    "(path, os.environ.get('NIX_SSL_CERT_FILE', ''), len(names),\n"
    " sorted(names & {'emSign ECC Root CA - G3', 'AAA Certificate Services'}))"
)


def reply(request: dict[str, Any]) -> Reply:
    if request["messages"][-1].get("role") == "user":
        return python(PROBE)
    return text("probed")


class TrustTests(unittest.TestCase):
    def test_kernel_openssl_reads_the_filtered_bundle(self) -> None:
        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "probe the trust store").close()
            app.idle(session)
            result = next(
                json.loads(part["value"])["value"]
                for entry in app.history(session)["items"]
                if entry["kind"] == "tool_result"
                for part in entry["content"]
                if part["kind"] == "json" and part["field"] == "result"
            )
            path, nix_path, roots, blocked = ast.literal_eval(result)
            self.assertTrue(path.startswith(str(app.home / "cache")), path)
            self.assertEqual(nix_path, path)
            self.assertGreater(roots, 0)
            self.assertEqual(blocked, [])


if __name__ == "__main__":
    unittest.main()
