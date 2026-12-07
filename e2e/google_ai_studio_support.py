"""Native Gemini HTTP assertions on the harness's scripted provider server."""

import http.server
import json
import urllib.parse
from collections.abc import Callable
from typing import Any

from harness import Provider


class GoogleAIStudioProvider(Provider):
    """Keep native endpoint, credential and catalog state on one provider route."""

    def __init__(
        self,
        script: Callable[..., Any],
        *,
        key: str,
        model: str = "gemini-fixture",
        count: Callable[..., Any] | None = None,
    ) -> None:
        super().__init__(script, chunk_size=4, count=count)
        self.key = key
        self.model = model
        self.base_url = self.url + "/v1beta"
        # One page; the paging rules are a property in the extension's tests.
        self.pages: dict[str, dict[str, Any]] = {
            "": {
                "models": [
                    {
                        "name": f"models/{model}",
                        "supportedGenerationMethods": ["generateContent"],
                    }
                ]
            }
        }
        self.http_requests: list[dict[str, Any]] = []
        self.catalog_requests: list[str] = []
        self.violations: list[str] = []

    def _checked(
        self,
        handler: http.server.BaseHTTPRequestHandler,
        check: Callable[[], None],
    ) -> bool:
        try:
            check()
        except (AssertionError, KeyError, TypeError, ValueError) as failure:
            with self._lock:
                self.violations.append(str(failure) or type(failure).__name__)
            self._json(handler, {"error": {"message": "invalid native request"}}, 400)
            return False
        return True

    def _transport(
        self, handler: http.server.BaseHTTPRequestHandler
    ) -> tuple[urllib.parse.SplitResult, dict[str, list[str]]]:
        headers = {key.lower(): value for key, value in handler.headers.items()}
        record: dict[str, Any] = {
            "path": handler.path,
            "headers": headers,
        }
        with self._lock:
            self.http_requests.append(record)
        assert headers.get("x-goog-api-key") == self.key, "missing native API key"
        assert "authorization" not in headers, "API key sent as Authorization"
        url = urllib.parse.urlsplit(handler.path)
        assert self.key not in handler.path, "API key leaked into URL"
        query = urllib.parse.parse_qs(url.query)
        assert "key" not in query, "API key query parameter"
        assert url.path.startswith(f"/t/{self.route}/v1beta/"), url.path
        return url, query

    @staticmethod
    def _json(
        handler: http.server.BaseHTTPRequestHandler, value: Any, status: int = 200
    ) -> None:
        payload = json.dumps(value).encode()
        handler.send_response(status)
        handler.send_header("Content-Type", "application/json")
        handler.end_headers()
        handler.wfile.write(payload)

    def _get(owner, self: http.server.BaseHTTPRequestHandler) -> None:
        def serve() -> None:
            url, query = owner._transport(self)
            assert url.path == f"/t/{owner.route}/v1beta/models", url.path
            assert set(query) <= {"pageToken", "pageSize"}, query
            token = query.get("pageToken", [""])[0]
            assert token in owner.pages, f"unexpected page token {token!r}"
            with owner._lock:
                owner.catalog_requests.append(token)
            owner._json(self, owner.pages[token])

        owner._checked(self, serve)

    def _post(owner, self: http.server.BaseHTTPRequestHandler) -> None:
        def check() -> None:
            url, query = owner._transport(self)
            model_path = f"/t/{owner.route}/v1beta/models/{owner.model}"
            if url.path.endswith(":countTokens"):
                assert url.path == model_path + ":countTokens", url.path
                assert query == {}, query
            else:
                assert url.path == model_path + ":streamGenerateContent", url.path
                assert query == {"alt": ["sse"]}, query

        if owner._checked(self, check):
            super()._post(self)

    def _count(
        owner, self: http.server.BaseHTTPRequestHandler, request: dict[str, Any]
    ) -> None:
        def check() -> None:
            assert set(request) == {"generateContentRequest"}, request
            content = request["generateContentRequest"]
            assert content["model"] == f"models/{owner.model}", content
            assert content["contents"], "count lost conversation contents"
            assert content["systemInstruction"]["parts"], "count lost instructions"
            assert content["tools"][0]["functionDeclarations"], "count lost tools"
            assert "generationConfig" not in content, (
                "count includes generation options"
            )

        if owner._checked(self, check):
            super()._count(self, request)
