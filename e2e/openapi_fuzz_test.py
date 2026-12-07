"""OpenAPI contract fuzzing against the real daemon HTTP API.

Fuzzes the live daemon's HTTP handlers against ``docs/openapi.yaml`` using
Schemathesis (built on Hypothesis and ``hypothesis_profiles``) to catch
request/response schema drift, undocumented status codes, wrong content types,
missing response headers, and unexpected 5xx errors that lower tiers cannot see
because routing, middleware, content negotiation, and extension dispatch only
meet in the assembled daemon.
"""

import sys
import unittest
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import requests
import schemathesis
import yaml
from hypothesis import HealthCheck, given, settings
from schemathesis.config import SchemathesisConfig
from schemathesis.core.result import Ok

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test"))

import hypothesis_profiles  # noqa: E402
from harness import Albedo, exclusive, operation_id  # noqa: E402

OPENAPI_PATH = ROOT / "docs/openapi.yaml"

# Endpoints enforce semantic, filesystem, precondition (ETag / If-Match), and
# resource-existence rules beyond JSON Schema, so schema-valid generated inputs
# legitimately return 4xx responses. Keep every other Schemathesis contract
# check enabled (status_code_conformance, content_type_conformance,
# response_schema_conformance, response_headers_conformance,
# not_a_server_error, etc.).
EXCLUDED_CHECKS = [schemathesis.checks.positive_data_acceptance]

# Operations excluded from live fuzzing because they would terminate the test
# daemon mid-run, spawn external network / SSH / provider side effects, or
# launch companion / gateway processes.
EXCLUDED_OPERATIONS: dict[tuple[str, str], str] = {
    ("POST", "/server/shutdown"): "drains and stops the test daemon mid-run",
    ("POST", "/hosts/{host}/probe"): "runs SSH probes to arbitrary generated hosts",
    ("POST", "/sessions/{session_id}/move"): (
        "initiates SSH session transfers to external hosts"
    ),
    ("PUT", "/auth/logins/{login_id}"): (
        "starts provider OAuth/device-code flows with outbound HTTP or local listeners"
    ),
    ("PATCH", "/server/iroh"): (
        "reconfigures iroh pairing and can start the companion against external relays"
    ),
    ("DELETE", "/server/iroh"): "stops/disables the iroh pairing companion",
    ("POST", "/server/iroh/invitations"): (
        "enables iroh pairing and launches the companion against external relays"
    ),
    ("POST", "/server/iroh/moves"): (
        "starts a relay move via the iroh companion against external relays"
    ),
    ("POST", "/server/iroh/moves/{move}"): (
        "confirms a relay move through an external iroh relay"
    ),
    ("POST", "/extensions/discord/bots"): (
        "starts live Discord gateway bot connections"
    ),
    ("PATCH", "/extensions/discord/bots/{bot_id}"): (
        "updates/restarts live Discord gateway bot connections"
    ),
}

CONTRACT_CONFIG = SchemathesisConfig.from_dict(
    {
        # Stop SSE endpoints right after their initial event so infinite event
        # streams never block the test suite.
        "max-stream-events": 1,
        "request-timeout": 5,
    }
)


@dataclass(frozen=True)
class _SeededRequest:
    method: str
    path: str
    expected_status: int = 200
    headers: dict[str, str] | None = None
    needs_session: bool = False
    query_session: bool = False
    query_workspace: bool = False
    query_profile: bool = False


SEEDED_READ_REQUESTS: tuple[_SeededRequest, ...] = (
    _SeededRequest("GET", "/server"),
    _SeededRequest("GET", "/models", query_profile=True),
    _SeededRequest("GET", "/auth"),
    _SeededRequest("GET", "/storage"),
    _SeededRequest("GET", "/usage"),
    _SeededRequest("GET", "/workspaces"),
    _SeededRequest("GET", "/hosts"),
    _SeededRequest("GET", "/settings"),
    _SeededRequest("GET", "/settings/capabilities"),
    _SeededRequest("GET", "/settings/extension_settings"),
    _SeededRequest("GET", "/settings/extensions"),
    _SeededRequest("GET", "/settings/mcp"),
    _SeededRequest("GET", "/settings/models"),
    _SeededRequest("GET", "/settings/providers"),
    _SeededRequest("GET", "/settings/ui"),
    _SeededRequest("GET", "/transfers/protocol"),
    _SeededRequest("GET", "/sessions"),
    _SeededRequest("GET", "/sessions", headers={"Accept": "text/event-stream"}),
    _SeededRequest("GET", "/sessions/{session_id}", needs_session=True),
    _SeededRequest(
        "GET",
        "/sessions/{session_id}/events",
        headers={"Accept": "text/event-stream"},
        needs_session=True,
    ),
    _SeededRequest("GET", "/sessions/{session_id}/configuration", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/context", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/context-window", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/history", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/status", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/catalog", needs_session=True),
    _SeededRequest(
        "GET",
        "/sessions/{session_id}/changes",
        expected_status=409,
        needs_session=True,
    ),
    _SeededRequest("GET", "/sessions/{session_id}/fast-mode", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/media", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/requests", needs_session=True),
    _SeededRequest("GET", "/extensions/webhooks/hooks"),
    _SeededRequest(
        "GET", "/extensions/webhooks/permissions/{session_id}", needs_session=True
    ),
    _SeededRequest("GET", "/extensions/discord/bots"),
    _SeededRequest("GET", "/extensions/photon/status"),
    _SeededRequest("GET", "/extensions/proxy/v1/models"),
    _SeededRequest("GET", "/extensions/work/items", query_workspace=True),
    _SeededRequest("GET", "/extensions/paperclips/items"),
    _SeededRequest("GET", "/extensions/personas/items", query_workspace=True),
    _SeededRequest("GET", "/extensions/schedule/jobs", query_session=True),
    _SeededRequest("GET", "/extensions/artifacts/items"),
    _SeededRequest("GET", "/extensions/skills/loads", query_session=True),
    _SeededRequest("GET", "/extensions/web-search/providers"),
    _SeededRequest("GET", "/extensions/browser/sessions"),
    _SeededRequest(
        "GET", "/extensions/browser/sessions/{session_id}", needs_session=True
    ),
    _SeededRequest(
        "GET", "/extensions/run/sessions/{session_id}/jobs", needs_session=True
    ),
    _SeededRequest(
        "GET",
        "/extensions/run/sessions/{session_id}/jobs/recent",
        needs_session=True,
    ),
    _SeededRequest(
        "GET", "/extensions/mail/sessions/{session_id}/queue", needs_session=True
    ),
    _SeededRequest(
        "GET", "/extensions/questions/sessions/{session_id}", needs_session=True
    ),
)


def _load_schema() -> Any:
    raw = yaml.safe_load(OPENAPI_PATH.read_text())
    # WHATWG / OpenAPI 3.2 SSE parsers synthesize `event: "message"` when no
    # `event:` line is sent on the wire. docs/openapi.yaml sets
    # `additionalProperties: false` on SessionSSE and CollectionSSE without an
    # `event` property, so allow the default `"message"` event name in-memory
    # while still validating `data` and rejecting any other SSE fields.
    schemas = raw.get("components", {}).get("schemas", {})
    for name in ("SessionSSE", "CollectionSSE"):
        sse_schema = schemas.get(name)
        if isinstance(sse_schema, dict):
            props = sse_schema.setdefault("properties", {})
            props.setdefault("event", {"type": "string", "const": "message"})
    return schemathesis.openapi.from_dict(raw, config=CONTRACT_CONFIG)


def _prepare_extensions(app: Albedo) -> None:
    """Mount optional extensions so their live HTTP services are fuzzed too."""
    app.write_extensions(
        {
            "enabled": {
                "proxy": True,
                "discord": True,
                "photon": True,
                "webhooks": True,
            }
        }
    )


def _clamp_long_poll(case: Any) -> None:
    """Cap ``POST /mail/forwarded/collect`` long-poll waits so fuzz cases finish
    immediately instead of holding the socket open for up to five minutes."""
    if (
        case.operation.method.upper() == "POST"
        and case.operation.path == "/mail/forwarded/collect"
        and isinstance(case.body, dict)
        and isinstance(case.body.get("wait_ms"), int)
    ):
        case.body = {**case.body, "wait_ms": 0}


@exclusive
class OpenAPIContractFuzzTest(unittest.TestCase):
    def test_daemon_operations_conform_to_openapi(self) -> None:
        schema = _load_schema()
        with (
            Albedo(prepare=_prepare_extensions) as app,
            requests.Session() as http_session,
        ):
            auth_headers = {"Authorization": f"Bearer {app.connection['token']}"}
            session_id = app.session(name="contract-fuzz")

            # 1. Validate 200 JSON and SSE responses on real seeded resources.
            for seeded in SEEDED_READ_REQUESTS:
                operation = schema[seeded.path][seeded.method]
                path_params = {"session_id": session_id} if seeded.needs_session else {}
                query: dict[str, Any] = {}
                if seeded.query_session:
                    query["session_id"] = session_id
                if seeded.query_workspace:
                    query["workspace"] = str(app.workspace)
                if seeded.query_profile and app.profile is not None:
                    query["provider_profile"] = app.profile
                headers = {**auth_headers, **(seeded.headers or {})}
                case = operation.Case(
                    path_parameters=path_params,
                    query=query or None,
                )
                with self.subTest(seeded=f"{seeded.method} {seeded.path}"):
                    response = case.call_and_validate(
                        base_url=app.base,
                        session=http_session,
                        headers=headers,
                        excluded_checks=EXCLUDED_CHECKS,
                    )
                    self.assertEqual(
                        response.status_code,
                        seeded.expected_status,
                        f"{seeded.method} {seeded.path}: {response.content[:200]!r}",
                    )

            # 2. Named regressions for bugs discovered by contract fuzzing.
            with self.subTest(regression="import_family_unknown_session"):
                op = schema["/transfers/{transfer_id}/import/family"]["POST"]
                case = op.Case(
                    path_parameters={"transfer_id": operation_id()},
                    body={
                        "origin": "peer-origin",
                        "host": "peer-host",
                        "stubs": [
                            {
                                "session_id": operation_id(),
                                "member": operation_id(),
                                "relation": "parent",
                                "name": "missing",
                            }
                        ],
                    },
                )
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 400)

            with self.subTest(regression="terminal_non_websocket_problem400"):
                op = schema["/terminals/{terminal_id}"]["GET"]
                case = op.Case(path_parameters={"terminal_id": "fuzz-term"})
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 400)

            with self.subTest(regression="paperclips_nul_message_400"):
                op = schema["/extensions/paperclips/items"]["POST"]
                case = op.Case(body={"message": "\u0000"})
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 400)

            with self.subTest(regression="paperclips_huge_id_400"):
                op = schema["/extensions/paperclips/items/{item_id}"]["DELETE"]
                case = op.Case(
                    path_parameters={"item_id": "999999999999999999999999999999"}
                )
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 400)

            with self.subTest(regression="schedule_huge_id_400"):
                op = schema["/extensions/schedule/jobs/{job_id}"]["PATCH"]
                case = op.Case(
                    path_parameters={"job_id": "999999999999999999999999999999"},
                    body={"prompt": "ping"},
                )
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 400)

            with self.subTest(regression="work_huge_id_400"):
                op = schema["/extensions/work/items/{item_id}"]["GET"]
                case = op.Case(
                    path_parameters={"item_id": "999999999999999999999999999999"},
                    query={"workspace": str(app.workspace)},
                )
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 400)

            with self.subTest(regression="models_unknown_provider_profile_409"):
                op = schema["/models"]["GET"]
                case = op.Case(query={"provider_profile": "unknown-profile"})
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                self.assertEqual(response.status_code, 409)

            # 3. Verify unauthenticated requests return schema-valid 401 on
            # DaemonBearer routes.
            for path in ("/server", "/sessions", "/settings", "/models"):
                with self.subTest(unauthenticated=f"GET {path}"):
                    case = schema[path]["GET"].Case()
                    response = case.call_and_validate(
                        base_url=app.base,
                        session=http_session,
                        excluded_checks=EXCLUDED_CHECKS,
                    )
                    self.assertEqual(response.status_code, 401)

            # 4. Fuzz all non-excluded operations against the live daemon.
            failures: list[str] = []
            fuzzed = 0
            for result in schema.get_all_operations():
                self.assertIsInstance(result, Ok)
                operation = result.ok()
                key = (operation.method.upper(), operation.path)
                if key in EXCLUDED_OPERATIONS:
                    continue
                fuzzed += 1

                @settings(
                    max_examples=hypothesis_profiles.cases(12),
                    deadline=None,
                    suppress_health_check=[
                        HealthCheck.too_slow,
                        HealthCheck.filter_too_much,
                        HealthCheck.data_too_large,
                    ],
                )
                @given(case=operation.as_strategy())
                def run_operation(case: Any) -> None:
                    _clamp_long_poll(case)
                    case.call_and_validate(
                        base_url=app.base,
                        session=http_session,
                        headers=auth_headers,
                        excluded_checks=EXCLUDED_CHECKS,
                    )

                try:
                    run_operation()
                except BaseException as exc:  # noqa: BLE001
                    failures.append(f"{key[0]} {key[1]}:\n{exc}")

            self.assertGreater(fuzzed, 180)
            if failures:
                self.fail(
                    f"{len(failures)}/{fuzzed} operations failed:\n\n"
                    + ("\n" + "=" * 72 + "\n").join(failures[:25])
                )


if __name__ == "__main__":
    unittest.main()
