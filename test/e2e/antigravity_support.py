"""Private, fail-closed transport build for real Antigravity adapter scenarios.

The runner still owns startup and teardown. Only its copied streaming
transport is redirected; production source, profiles and endpoint policy are
unchanged.
"""

import json
from pathlib import Path
import re
import shlex
import shutil
import subprocess

from harness import Albedo, Provider, Reply, ROOT

ENDPOINT = "https://daily-cloudcode-pa.googleapis.com"
INFERENCE = ENDPOINT + "/v1internal:streamGenerateContent?alt=sse"
TOKEN = "fixture-antigravity"
SIGNATURE = "Zml4dHVyZS1zaWduYXR1cmU="
GEMINI = "gemini-3-flash"
CLAUDE = "claude-opus-5-5"
GUARD = Path(__file__).with_name("albedo_antigravity_offline.erl")
TRANSPORT = "albedo_http"
HTTPC = "albedo_httpc"
# The OTP application each replaced module ships in.
APPLICATIONS = {TRANSPORT: "albedo_http", HTTPC: "albedo"}

# No inets entry point in the private build can contact a provider. Retain
# the production exports so an added front door fails fixture setup.
HTTP_STUB = """-module(albedo_httpc).
-export([get/4, request/6, request/7]).
get(U, H, T, C) -> request(get, U, H, none, T, C).
request(M, U, H, B, T, C) -> request(M, U, H, B, T, C, true).
request(_, _, _, _, _, _, _) -> {error, offline_fixture}.
"""


# The streaming client's routing seam, `destination` in albedo_http.gleam,
# as its generated Erlang: the identity on its first argument.
SEAM = (
    "[{function, _, destination, 2, Clauses}] = [F || {function, _, destination, 2, _} = F <- Forms], "
    "[{clause, _, [{var, _, Url}, {var, _, '_'}], [], [{var, _, Url}]}] = Clauses"
)


def compile_offline(ebin: Path, source: Path, home: Path, target: str) -> None:
    """Compile replacements without touching the checkout or a running VM."""
    route = re.fullmatch(r"http://127\.0\.0\.1:([0-9]+)/t/[0-9]+", target)
    if not home.is_absolute() or route is None or not 0 < int(route[1]) < 65536:
        raise ValueError("offline fixture requires an absolute home and loopback route")

    def literal(value: str) -> str:
        return "<<" + ",".join(str(byte) for byte in value.encode()) + ">>"

    def chars(value: str) -> str:
        return f"unicode:characters_to_list({literal(value)})"

    routed = (
        "destination(Url, Headers) -> albedo_antigravity_offline:route("
        f"Url, Headers, {literal(target)}, {literal(str(home))})."
    )
    # Rewrite the build's generated Erlang for the transport, read back from
    # its debug info, so only `destination` differs from production.
    built = ROOT / f"build/dev/erlang/{APPLICATIONS[TRANSPORT]}/ebin/{TRANSPORT}.beam"
    patch = f"""
        {{ok, {{Module, [{{debug_info, {{debug_info_v1, Backend, Data}}}}]}}}} =
            beam_lib:chunks({chars(str(built))}, [debug_info]),
        {{ok, Forms}} = Backend:debug_info(erlang_v1, Module, Data, []),
        Seam = try {SEAM}, ok catch error:_ -> changed end,
        Seam =:= ok orelse begin
            io:format(standard_error, "stream transport interception point changed~n", []),
            halt(1)
        end,
        {{ok, Tokens, _}} = erl_scan:string({chars(routed)}),
        {{ok, Routed}} = erl_parse:parse_form(Tokens),
        Patched = [case F of {{function, _, destination, 2, _}} -> Routed; _ -> F end || F <- Forms],
        {{ok, Module, Beam}} = compile:forms(Patched, [debug_info, binary, return_errors]),
        ok = file:write_file({chars(str(ebin / (TRANSPORT + ".beam")))}, Beam),
        halt().
    """
    patched = subprocess.run(
        ["erl", "-noshell", "-eval", patch], capture_output=True, text=True
    )
    if patched.returncode != 0:
        raise AssertionError(patched.stderr or patched.stdout)
    source.mkdir()
    original = (ROOT / "src/albedo/harness/sdk/albedo_httpc.erl").read_text()

    def exports(text: str) -> set[str]:
        return set(
            re.findall(
                r"\b[a-z_]+/[0-9]+", text.split("-export([", 1)[1].split("]).", 1)[0]
            )
        )

    if exports(original) != exports(HTTP_STUB):
        raise AssertionError("non-streaming HTTP exports changed")
    (source / f"{HTTPC}.erl").write_text(HTTP_STUB)
    subprocess.run(
        [
            "erlc",
            "-Wall",
            "-Werror",
            "-o",
            str(ebin),
            str(GUARD),
            *map(str, source.glob("*.erl")),
        ],
        check=True,
        text=True,
    )


def prepare(app: Albedo, provider: Provider) -> None:
    """Install a sealed private build and dummy accounts before exclusive boot."""
    if app.daemon.concurrent or app.daemon.booted:
        raise AssertionError("Antigravity fixture requires a fresh exclusive daemon")
    original = Path(app.env["ALBEDO_DAEMON"]).parent
    for module, application in APPLICATIONS.items():
        built = ROOT / f"build/dev/erlang/{application}/ebin/{module}.beam"
        if (
            original / f"{application}/ebin/{module}.beam"
        ).read_bytes() != built.read_bytes():
            raise AssertionError("snapshot differs from the current daemon build")
    snapshot = app.root / "antigravity-daemon"
    shutil.copytree(original, snapshot)
    for module, application in APPLICATIONS.items():
        directory = snapshot / application / "ebin"
        directory.chmod(directory.stat().st_mode | 0o200)
        (directory / f"{module}.beam").unlink()
    # Every replacement goes in albedo's ebin, which the boot code path holds
    # beside albedo_http's.
    ebin = snapshot / "albedo/ebin"
    (app.home / ".antigravity-offline").write_text("offline fixture\n")
    compile_offline(ebin, app.root / "offline-source", app.home, provider.url)
    subprocess.run(
        [
            str(ROOT / "priv/bin/albedo-daemon"),
            "erl",
            "-pa",
            *map(str, snapshot.glob("*/ebin")),
            "-noshell",
            "-eval",
            'application:ensure_all_started(crypto), {ok, nil} = albedo@daemon@build_identity:seal_build(unicode:characters_to_binary(os:getenv("ALBEDO_BUILD_APP"))), halt().',
        ],
        check=True,
        capture_output=True,
        text=True,
        env={**app.env, "ALBEDO_BUILD_APP": str(snapshot / "albedo")},
    )
    launcher = snapshot / "albedo-daemon"
    launcher.write_text(
        "#!/bin/sh\nset -eu\n"
        f'test "${{ALBEDO_HOME-}}" = {shlex.quote(str(app.home))}\n'
        f"exec {shlex.quote(str(ROOT / 'priv/bin/albedo-daemon'))} erl -pa {shlex.quote(str(snapshot))}/*/ebin -eval 'albedo@@main:run(albedo)' -noshell -extra \"$@\"\n"
    )
    launcher.chmod(0o700)
    app.env.update(ALBEDO_DAEMON=str(launcher), ALBEDO_STANDBY="0")
    app.write_extensions({"quota": {"enabled": False}})
    app.store_secrets(
        "accounts",
        {
            "google-antigravity": [
                {
                    "type": "oauth",
                    "access": TOKEN,
                    "refresh": "fixture-refresh",
                    "expires": 9999999999999,
                    "projectId": "fixture-project",
                    "email": "fixture@example.invalid",
                    "extension_metadata": {"keep": True},
                }
            ]
        },
    )
    (app.home / "antigravity.json").write_text(
        json.dumps(
            {
                "version": "2.32.1",
                "models": [
                    {
                        "id": name,
                        "name": name,
                        "context": 200000,
                        "output": 8192,
                        "images": True,
                        "modelEnum": "FIXTURE_" + name.upper().replace("-", "_"),
                    }
                    for name in [GEMINI, CLAUDE + "-low", CLAUDE + "-high"]
                ],
                "renamed": {},
            }
        )
    )


def session_number(seed: str) -> str:
    value = 0xCBF29CE484222325
    for byte in seed.encode():
        value = ((value ^ byte) * 0x100000001B3) & ((1 << 64) - 1)
    return str(value if value < (1 << 63) else value - (1 << 64))


def limit_response(details: object) -> Reply:
    """A Google HTTP failure with structured details, rather than SSE events."""
    return Reply(
        "error",
        status=429,
        error_body={
            "error": {"code": 429, "status": "RESOURCE_EXHAUSTED", "details": details}
        },
    )


# Google's suspension body as reported in oh-my-pi issue 18341
# (https://github.com/can1357/oh-my-pi/issues/18341), whitespace aside.
SUSPENSION = {
    "error": {
        "code": 403,
        "message": "This service has been disabled in this account for violation of Terms of Service. Please submit an appeal to continue using this product.",
        "status": "PERMISSION_DENIED",
        "details": [
            {
                "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                "reason": "TOS_VIOLATION",
                "domain": "cloudcode-pa.googleapis.com",
                "metadata": {
                    "uiMessage": "true",
                    "appeal_url": "https://forms.gle/hGzM9MEUv2azZsrb9",
                    "appeal_url_link_text": "Submit Appeal",
                },
            }
        ],
    }
}


def suspension_response() -> Reply:
    """Google refusing a suspended account, rather than SSE events."""
    return Reply("error", status=403, error_body=SUSPENSION)
