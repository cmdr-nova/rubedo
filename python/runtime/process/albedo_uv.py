"""Select and cache uv release archives on the daemon host."""

import os
import re
from pathlib import Path
lazy import tempfile
lazy from urllib.request import Request, urlopen

from albedo_user_agent import USER_AGENT

_ASSETS = frozendict(
    {
        ("Darwin", "arm64"): "aarch64-apple-darwin",
        ("Darwin", "x86_64"): "x86_64-apple-darwin",
        ("Linux", "aarch64"): "aarch64-unknown-linux-musl",
        ("Linux", "x86_64"): "x86_64-unknown-linux-musl",
    }
)


def latest_release() -> str:
    releases = "https://github.com/astral-sh/uv/releases"
    request = Request(
        "https://github.com/astral-sh/uv/releases/latest",
        headers={"User-Agent": USER_AGENT},
        method="HEAD",
    )
    with urlopen(request, timeout=15) as response:  # noqa: S310  # fixed GitHub HTTPS URL
        tag = response.geturl().removeprefix(f"{releases}/tag/")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError(f"unexpected uv release URL: {tag}")
    return tag


def release(system: str, arch: str) -> tuple[str, str]:
    platform = _ASSETS.get((system, arch))
    if platform is None:
        raise ValueError(f"no Albedo uv bootstrap for {system} {arch}")
    return latest_release(), platform


def archive(version: str, platform: str) -> bytes:
    name = f"uv-{platform}.tar.gz"
    home = Path(os.environ.get("ALBEDO_HOME") or "~/.albedo").expanduser()
    path = home / "cache" / "uv" / version / name
    try:
        return path.read_bytes()
    except FileNotFoundError:
        pass

    url = f"https://github.com/astral-sh/uv/releases/download/{version}/{name}"
    request = Request(url, headers={"User-Agent": USER_AGENT})
    with urlopen(request, timeout=60) as response:  # noqa: S310  # fixed GitHub HTTPS URL
        data = response.read()
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
        partial = Path(output.name)
        try:
            output.write(data)
            output.flush()
            partial.replace(path)
        finally:
            partial.unlink(missing_ok=True)
    return data
