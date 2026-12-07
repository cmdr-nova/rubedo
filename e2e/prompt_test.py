"""The composed request of a real daemon's installed extensions says each
thing once, and python is its only tool.

Every extension writes its own instructions, context and tool schemas, and
nothing else reads them side by side: a skill's description was sent twice
(skills context and the command list), an MCP server's operations were both
native tools and Python bindings, and the core text said there were no
separate tool calls while the request carried two dozen. Only the daemon
discovers and composes every installed extension, so this reads one real
request.
"""

import re
import unittest
from collections.abc import Iterable, Iterator
from typing import Any

from harness import Albedo, Provider, text

# Shorter sentences (a usage line, "Failures raise SkillsError.") may recur.
SENTENCE = 60


def strings(value: Any) -> Iterator[str]:
    """Every string in a decoded request, depth first."""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)


def repeated(texts: Iterable[str]) -> list[str]:
    """Sentences of SENTENCE characters or more that appear more than once."""
    seen, twice = set(), set()
    for value in texts:
        for sentence in re.split(r"(?<=[.!?])\s+|\n+", value):
            cleaned = sentence.strip()
            if len(cleaned) < SENTENCE:
                continue
            (twice if cleaned in seen else seen).add(cleaned)
    return sorted(twice)


class PromptTest(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda request: text("done"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def request(self) -> dict[str, Any]:
        session = self.app.session()
        self.app.prompt(session, "PROMPT_TEST_TURN").close()
        self.app.idle(session)
        return self.provider.requests[-1]["request"]

    def test_the_composed_request_offers_python_alone_and_says_each_thing_once(
        self,
    ) -> None:
        request = self.request()
        self.assertEqual([tool["name"] for tool in request["tools"]], ["python"])
        for tool in request["tools"]:
            schema = tool["parameters"]
            if tool["strict"]:
                self.assertEqual(
                    sorted(schema["required"]), sorted(schema["properties"]), tool
                )
        texts = [value for value in strings(request) if "PROMPT_TEST_TURN" not in value]
        self.assertEqual(repeated(texts), [])


if __name__ == "__main__":
    unittest.main()
