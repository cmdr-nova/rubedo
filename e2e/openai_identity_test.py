"""An OpenAI-compatible endpoint is told which client and session sent a request.

A gateway in front of several upstream accounts keeps a conversation on one
account, and so on one prompt cache, by the session its requests name, and
tells its clients apart by user agent. The headers are attached where the
extension hands its exchange to the transport, so only a request that reaches
a real endpoint shows them.
"""

import unittest

from harness import Albedo, Provider, text


class OpenAIIdentityTest(unittest.TestCase):
    def test_turn_and_title_requests_name_albedo_and_their_session(self) -> None:
        for protocol in ("chat_completions", "responses"):
            with self.subTest(protocol=protocol):
                provider = Provider(lambda _request: text("ok"))
                self.addCleanup(provider.close)
                with Albedo(provider, protocol=protocol) as app:
                    session = app.session()
                    app.prompt(session, "hello").close()
                    app.idle(session)
                    sent = provider.requests + provider.title_requests
                    self.assertTrue(provider.requests, "no turn request arrived")
                    for request in sent:
                        headers = request["headers"]
                        self.assertEqual(headers.get("user-agent"), "albedo", headers)
                        self.assertEqual(headers.get("session-id"), session, headers)


if __name__ == "__main__":
    unittest.main()
