"""The private transport must refuse credentials and destinations before I/O.

Daemon scenarios only send valid fixture requests. These probes exercise the
replacement transport itself, including unchanged production header validation.
"""

import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
from antigravity_support import INFERENCE, compile_offline

EBINS = [
    str(path)
    for path in sorted(
        (Path(__file__).resolve().parents[2] / "apps/albedo/build/dev/erlang").glob(
            "*/ebin"
        )
    )
]


class AntigravityOfflineTests(unittest.TestCase):
    def test_only_the_dummy_token_exact_route_and_private_home_are_allowed(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as temporary, socket.socket() as listener:
            root = Path(temporary)
            home = root / "home"
            home.mkdir()
            (home / ".antigravity-offline").write_text("offline fixture\n")
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.setblocking(False)
            target = f"http://127.0.0.1:{listener.getsockname()[1]}/t/1"
            compile_offline(root, root / "source", home, target)

            def literal(value: str) -> str:
                return f"<<{json.dumps(value)}>>"

            probe = f"""
                URL = {literal(INFERENCE)}, Target = {literal(target)}, Home = {literal(str(home))},
                Good = [{{<<"authorization">>, <<"Bearer fixture-antigravity">>}}],
                Options = albedo_http:options(),
                true = os:putenv("ALBEDO_HOME", binary_to_list(Home)),
                Expected = <<Target/binary, "/v1internal:streamGenerateContent?alt=sse">>,
                Expected = albedo_antigravity_offline:route(URL, Good, Target, Home),
                Wrong = [{{<<"authorization">>, <<"Bearer not-a-credential">>}}],
                Duplicate = Good ++ Wrong,
                lists:foreach(fun(Headers) ->
                    <<>> = albedo_antigravity_offline:route(URL, Headers, Target, Home),
                    {{error, invalid_url}} = albedo_http:open(Options, URL, Headers, <<>>, 100)
                end, [[], Wrong, Duplicate]),
                {{error, invalid_headers}} = albedo_http:open(Options, URL,
                    [{{<<"x-test">>, <<"bad", 13, 10, "header">>}} | Good], <<>>, 100),
                {{error, invalid_url}} = albedo_http:open(Options, <<"https://example.invalid/">>, Good, <<>>, 100),
                lists:foreach(fun(Bad) ->
                    <<>> = albedo_antigravity_offline:route(URL, Good, Bad, Home)
                end, [<<"https://127.0.0.1:80/t/1">>, <<"http://localhost:80/t/1">>,
                      <<"http://127.0.0.1:0/t/1">>, <<"http://127.0.0.1:65536/t/1">>,
                      <<"http://user@127.0.0.1:80/t/1">>, <<Target/binary, "?q=1">>,
                      <<Target/binary, "#fragment">>, <<Target/binary, "/extra">>]),
                true = os:putenv("ALBEDO_HOME", "not-the-fixture-home"),
                <<>> = albedo_antigravity_offline:route(URL, Good, Target, Home),
                true = os:putenv("ALBEDO_HOME", binary_to_list(Home)),
                ok = file:delete(filename:join(binary_to_list(Home), ".antigravity-offline")),
                <<>> = albedo_antigravity_offline:route(URL, Good, Target, Home),
                Buffered = fun(Method, Body, Follow) ->
                    'albedo_http@buffered':send(Options, Method, URL, Good, Body, {{timeouts, 100, 100}}, Follow)
                end,
                {{error, {{httpc, offline_fixture}}}} = Buffered(<<"GET">>, none, true),
                {{error, {{httpc, offline_fixture}}}} = Buffered(<<"HEAD">>, none, false),
                {{error, {{httpc, offline_fixture}}}} = Buffered(<<"POST">>, {{some, {{body, <<"application/json">>, <<"{{}}">>}}}}, true),
                {{options, Route, Trust, _}} = Options,
                Guarded = {{options, Route, Trust, {{some, fun() -> {{ok, nil}} end}}}},
                {{error, {{stream, invalid_url}}}} =
                    'albedo_http@buffered':send(Guarded, <<"GET">>, URL, [], none, {{timeouts, 100, 100}}, true),
                halt().
            """
            result = subprocess.run(
                # The build supplies the Gleam transport. Each -pa directory
                # goes to the front of the path, so the replacements in root,
                # named last, shadow the build's native modules.
                [
                    "erl",
                    "+S",
                    "2:2",
                    "-pa",
                    *EBINS,
                    str(root),
                    "-noshell",
                    "-eval",
                    probe,
                ],
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            with self.assertRaises(BlockingIOError):
                listener.accept()


if __name__ == "__main__":
    unittest.main()
