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
        q_exec = shlex.quote(executable)
        seed = (
            "  sync*) req=$(mktemp); trap 'rm -f \"$req\"' EXIT; "
            f"{q_exec} export --offline --locked --no-dev --no-emit-project "
            '--format requirements.txt --output-file "$req" >/dev/null; '
            f"{q_exec} pip install --offline --no-index --require-hashes "
            f"--find-links {shlex.quote(wheels)} "
            '--python "$UV_PROJECT_ENVIRONMENT/bin/python" '
            '-r "$req" >&2; rm -f "$req";;\n'
            if wheels
            else ""
        )
        script = (
            '#!/bin/sh\nset -eu\ncase "$*" in\n'
            '  *"python install --no-bin 3.14") touch "$HOME/installed"; exit;;\n'
            '  *"python find --managed-python 3.14") '
            f'test -f "$HOME/installed" && echo {shlex.quote(sys.executable)}; exit;;\n'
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
