"""The composed request says each thing once, and python is its only tool,
with or without an ACP editor's MCP servers.

Every extension writes its own instructions, context and tool schemas, and
nothing else reads them side by side: a skill's description was sent twice
(skills context and the command list), an MCP server's operations were both
native tools and Python bindings, and the core text said there were no
separate tool calls while the request carried two dozen.
"""

import base64
import json
import re
import secrets
import sys
import unittest
from collections.abc import Iterable, Iterator
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    exclusive,
    mcp_operations,
    operation_id,
    text,
)

SERVER = Path(__file__).with_name("fake_mcp_server.py")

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

    def test_python_is_the_only_tool(self) -> None:
        request = self.request()
        self.assertEqual([tool["name"] for tool in request["tools"]], ["python"])

    def test_a_strict_tool_requires_every_property_it_declares(self) -> None:
        for tool in self.request()["tools"]:
            schema = tool["parameters"]
            if tool["strict"]:
                self.assertEqual(
                    sorted(schema["required"]), sorted(schema["properties"]), tool
                )

    def test_no_sentence_is_sent_twice(self) -> None:
        request = self.request()
        texts = [value for value in strings(request) if "PROMPT_TEST_TURN" not in value]
        self.assertEqual(repeated(texts), [])


# exclusive: configures a global MCP server and enables mcp for every session
@exclusive
class EditorPromptTest(unittest.TestCase):
    """An ACP editor's MCP servers beside configured ones: still python only,
    and the binding both MCP extensions describe is described once."""

    def setUp(self) -> None:
        self.provider = Provider(lambda request: text("done"))
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.write_extensions(
                {
                    "enabled": {"mcp": True},
                    "mcp": {
                        "servers": {
                            "fake": {
                                "type": "stdio",
                                "command": sys.executable,
                                "args": [str(SERVER)],
                            }
                        }
                    },
                }
            )

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def test_an_editor_s_servers_join_the_binding_not_the_tools(self) -> None:
        token = base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=")
        headers = {"Albedo-Attachment-Token": token.decode()}
        session = operation_id()
        editor = {"name": "editor", "command": sys.executable, "args": [str(SERVER)]}
        self.app.api(
            f"/sessions/{session}",
            {
                "kind": "acp",
                "workspace": str(self.app.workspace),
                "mcp_servers": [{**editor, "env": []}],
            },
            method="PUT",
            headers={**headers, "If-None-Match": "*"},
        ).close()
        self.app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {
                "kind": "acp_prompt",
                "blocks": [{"type": "text", "text": "PROMPT_TEST_TURN"}],
            },
            method="PUT",
            headers=headers,
        ).close()
        self.app.idle(session)
        request = self.provider.requests[-1]["request"]
        self.assertEqual([tool["name"] for tool in request["tools"]], ["python"])
        self.assertEqual(mcp_operations(request), ["editor/echo", "fake/echo"])
        self.assertEqual(json.dumps(request).count("await mcp.search("), 1)
        texts = [value for value in strings(request) if "PROMPT_TEST_TURN" not in value]
        self.assertEqual(repeated(texts), [])


if __name__ == "__main__":
    unittest.main()
