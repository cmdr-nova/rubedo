"""Offline Astral release for loopback SSH. Environment sync runs the real uv."""

import io
import os
import re
import shlex
import shutil
import sys
import tarfile
from email.message import Message
from pathlib import Path
from urllib.request import BaseHandler, Request
from urllib.response import addinfourl

_RELEASES = "https://github.com/astral-sh/uv/releases"
_VERSION = "1.2.3"


class ReleaseResponse(addinfourl):
    msg = "OK"


class UvRelease(BaseHandler):
    def default_open(self, request: Request) -> addinfourl | None:
        url = request.full_url
        if url == _RELEASES + "/latest":
            if request.get_method() != "HEAD":
                raise AssertionError(
                    f"unexpected uv release request: {request.get_method()}"
                )
            failure = os.getenv("UV_TEST_RELEASE_UNAVAILABLE_FILE")
            if failure and Path(failure).exists():
                raise OSError("fixture uv release unavailable")
            return ReleaseResponse(
                io.BytesIO(), Message(), f"{_RELEASES}/tag/{_VERSION}", 200
            )
        if not url.startswith(_RELEASES + "/"):
            return None
        match = re.fullmatch(
            re.escape(f"{_RELEASES}/download/{_VERSION}/") + r"(uv-[\w-]+)\.tar\.gz",
            url,
        )
        if match is None:
            raise AssertionError(f"unexpected uv release asset: {url}")
        executable = shutil.which("uv")
        if executable is None:
            raise RuntimeError("loopback SSH tests need the development shell's uv")
        # Only the interpreter download is simulated. Venv creation and locked
        # sync use uv from the development shell, with network disabled.
        # uv sync follows the locked registry URL on a cold cache. Seed the
        # fake host with the wheels supplied by the development shell first.
        wheels = os.getenv("UV_TEST_WHEELS")
        # Mixed-version tests run an older reference daemon whose uv.lock can
        # pin different versions than this checkout's UV_TEST_WHEELS.
        relax_lock = os.getenv("UV_TEST_RELAX_LOCK") == "1"
        q_exec = shlex.quote(executable)
        q_py = shlex.quote(sys.executable)
        split_reqs = (
            "import re, sys; "
            "src, hashed, direct = sys.argv[1:4]; "
            "h_out, d_out = [], []; "
            "skip = False\n"
            "for line in open(src):\n"
            "    s = line.strip()\n"
            "    if skip:\n"
            "        skip = s.endswith('\\\\')\n"
            "        continue\n"
            "    m = re.match(r'^([A-Za-z0-9_.-]+)\\s*@\\s*https?://', s)\n"
            "    if m:\n"
            "        d_out.append(m.group(1) + '\\n')\n"
            "        skip = s.endswith('\\\\')\n"
            "    else:\n"
            "        h_out.append(line)\n"
            "open(hashed, 'w').writelines(h_out)\n"
            "open(direct, 'w').writelines(d_out)\n"
        )
        seed = (
            (
                "  sync*) "
                f"{q_exec} export --offline --locked --no-dev --no-emit-project "
                "--format requirements.txt >/dev/null; "
                f"{q_exec} pip install --offline --no-index --no-deps "
                '--python "$UV_PROJECT_ENVIRONMENT/bin/python" '
                f"{shlex.quote(wheels)}/*.whl >&2; exit 0;;\n"
                if relax_lock
                else "  sync*) req=$(mktemp); hashed=$(mktemp); direct=$(mktemp); "
                'trap \'rm -f "$req" "$hashed" "$direct"\' EXIT; '
                f"{q_exec} export --offline --locked --no-dev --no-emit-project "
                '--format requirements.txt --output-file "$req" >/dev/null; '
                f"{q_py} -c {shlex.quote(split_reqs)} "
                '"$req" "$hashed" "$direct"; '
                f"{q_exec} pip install --offline --no-index --require-hashes "
                f"--find-links {shlex.quote(wheels)} "
                '--python "$UV_PROJECT_ENVIRONMENT/bin/python" '
                '-r "$hashed" >&2; '
                'if [ -s "$direct" ]; then '
                f"{q_exec} pip install --offline --no-index --no-deps "
                f"--find-links {shlex.quote(wheels)} "
                '--python "$UV_PROJECT_ENVIRONMENT/bin/python" '
                '-r "$direct" >&2; '
                'rm -f "$req" "$hashed" "$direct"; exit 0; fi; '
                'rm -f "$req" "$hashed" "$direct";;\n'
            )
            if wheels
            else ""
        )
        script = (
            '#!/bin/sh\nset -eu\ncase "$*" in\n'
            '  *"python install --no-bin 3.15") touch "$HOME/installed"; exit;;\n'
            '  *"python find --managed-python 3.15") '
            f'test -f "$HOME/installed" && echo {q_py}; exit;;\n'
            f"{seed}"
            "esac\n"
            f'UV_OFFLINE=1 exec {q_exec} "$@"\n'
        ).encode()
        payload = io.BytesIO()
        with tarfile.open(fileobj=payload, mode="w:gz") as archive:
            member = tarfile.TarInfo(f"{match[1]}/uv")
            member.size = len(script)
            archive.addfile(member, io.BytesIO(script))
        payload.seek(0)
        return ReleaseResponse(payload, Message(), url, 200)
