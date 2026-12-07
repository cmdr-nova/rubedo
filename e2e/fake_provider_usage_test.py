"""The fake provider reports flat usage unless asked to measure: with
`usage="proportional"` a reply that names no usage reports input tokens from
the request's bytes and output from the reply's, and a reply that names its own
usage keeps it. Suites that exercise sizing rely on this fixture; the daemon is
not involved, so this checks it directly."""

import json
import unittest
import urllib.request
from typing import Any

from harness import Provider, Reply, text


def ask(provider: Provider, body: dict[str, Any]) -> dict[str, Any]:
    request = urllib.request.Request(
        provider.url + "/responses",
        json.dumps(body).encode(),
        {"content-type": "application/json"},
    )
    with urllib.request.urlopen(request) as response:
        events = [
            json.loads(line[len("data: ") :])
            for line in response.read().decode().splitlines()
            if line.startswith("data: {")
        ]
    return next(e for e in events if e["type"] == "response.completed")["response"][
        "usage"
    ]


class FakeProviderUsageTests(unittest.TestCase):
    def provider(self, reply: Reply, **options: Any) -> Provider:
        provider = Provider(lambda _request: reply, **options)
        self.addCleanup(provider.close)
        return provider

    def test_flat_is_the_default_whatever_the_request_and_reply_weigh(self) -> None:
        provider = self.provider(text("x" * 700))
        usage = ask(provider, {"input": [{"role": "user", "content": "y" * 7000}]})
        self.assertEqual((usage["input_tokens"], usage["output_tokens"]), (10, 20))

    def test_proportional_reports_what_the_request_and_reply_weigh(self) -> None:
        provider = self.provider(text("x" * 700), usage="proportional")
        small = ask(provider, {"input": [{"role": "user", "content": "y" * 700}]})
        large = ask(provider, {"input": [{"role": "user", "content": "y" * 7000}]})
        self.assertGreater(large["input_tokens"], 9 * small["input_tokens"])
        self.assertEqual(large["output_tokens"], round(700 / 3.5))
        self.assertGreater(small["input_tokens"], 100)

    def test_a_reply_that_names_its_usage_keeps_it(self) -> None:
        provider = self.provider(
            text("ok", usage={"input_tokens": 10, "output_tokens": 20}),
            usage="proportional",
        )
        usage = ask(provider, {"input": [{"role": "user", "content": "y" * 7000}]})
        self.assertEqual((usage["input_tokens"], usage["output_tokens"]), (10, 20))


if __name__ == "__main__":
    unittest.main()
