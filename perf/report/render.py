"""Build the perf site, one static app that reads every run from okami.mom's records."""

import argparse
import hashlib
import html
import http.server
import json
import re
import sys
from collections.abc import Mapping
from pathlib import Path
from string.templatelib import Template
from typing import Any, override

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from records import COLLECTION, DID

from safety import SecretScanner

SCANNER = SecretScanner()


def write_file(path: str | Path, content: str | bytes) -> None:
    SCANNER.check(content, label=str(path))
    if isinstance(content, bytes):
        Path(path).write_bytes(content)
    else:
        Path(path).write_text(content, encoding="utf-8")


def read_result(path: str | Path) -> dict[str, Any]:
    content = Path(path).read_text(encoding="utf-8")
    SCANNER.check(content, label=str(path))
    result = json.loads(content)
    if result["schema"] != 1 or result["mode"] != "replay":
        raise ValueError(f"unsupported performance result: {path}")
    if not re.fullmatch(r"[0-9a-f]{40}", result["commit"]):
        raise ValueError("commit must be a full lowercase SHA")
    return result


ECHARTS = "https://cdn.jsdelivr.net/npm/echarts@6.1.0/dist/echarts.min.js"
# sha384 of dist/echarts.min.js from the npm tarball, checked against the
# registry's sha512 and against jsDelivr's copy (byte-identical).
ECHARTS_SRI = "sha384-C2iskrW/uPW46KzOjrvJIQo4YkV8lkD+QS0CrDN18IIPIpT/g2USu8bTP3nvmIAD"


def summary(result: dict[str, Any]) -> dict[str, Any]:
    """The numbers pages compare across runs, small enough for every record."""
    return {
        "gated": result["gated"],
        "scenarios": {
            name: {
                "memory": {m: v["median"] for m, v in scenario["memory"].items()},
                "wire": scenario["wire"],
            }
            for name, scenario in result["scenarios"].items()
        },
    }


ASSETS = ("app.js", "routes.js", "style.css")


def _html(template: Template) -> str:
    """Render an HTML template, escaping text/attributes and script JSON."""
    parts: list[str] = []
    for item in template:
        if isinstance(item, str):
            parts.append(item)
        elif item.format_spec == "json":
            parts.append(
                json.dumps(item.value, separators=(",", ":")).replace("<", "\\u003c")
            )
        elif item.format_spec:
            raise ValueError(f"unsupported HTML template spec: {item.format_spec!r}")
        else:
            parts.append(html.escape(str(item.value), quote=True))
    return "".join(parts)


def page(config: Mapping[str, Any], assets_version: str) -> str:
    """The one HTML page every route is served; the app draws the route."""
    # Absolute paths: wisp rewrites them to the site's root on sites.wisp.place.
    v = assets_version
    return _html(
        t"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>albedo perf</title><link rel="stylesheet" href="/style.css?v={v}">
</head><body><div id="app"></div>
<noscript><main><p>This page draws albedo's perf runs from the
<code>{COLLECTION}</code> records in okami.mom's repo
and needs JavaScript.</p></main></noscript>
<script type="application/json" id="config">{config:json}</script>
<script src="{ECHARTS}" integrity="{ECHARTS_SRI}" crossorigin="anonymous"></script>
<script src="/routes.js?v={v}"></script><script src="/app.js?v={v}"></script>
</body></html>"""
    )


def digest(named: Mapping[str, bytes]) -> str:
    """sha256 over (name, bytes) pairs in name order, as hex."""
    hasher = hashlib.sha256()
    for name, content in sorted(named.items()):
        hasher.update(f"{name}\0{len(content)}\0".encode())
        hasher.update(content)
    return hasher.hexdigest()


def build_site(directory: str | Path, did: str = DID, pds: str | None = None) -> str:
    """Write the site and return its version, a hash of everything it serves."""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    here = Path(__file__).parent
    named = {name: (here / name).read_bytes() for name in ASSETS}
    config = {"did": did, "pds": pds, "collection": COLLECTION}
    named["index.html"] = page(config, digest(named)[:12]).encode()
    version = digest(named)
    named["version.json"] = json.dumps({"version": version}).encode()
    for name, content in named.items():
        write_file(directory / name, content)
    return version


def serve(directory: str | Path, port: int) -> None:
    """Serve a built site locally, answering unknown paths with index.html as wisp
    does."""
    directory = Path(directory)

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args: Any, **kwargs: Any) -> None:
            super().__init__(*args, directory=str(directory), **kwargs)

        @override
        def send_head(self) -> Any:
            path = self.path.split("?", 1)[0]
            if not (directory / path.lstrip("/")).is_file():
                self.path = "/index.html"
            return super().send_head()

    print(f"serving http://127.0.0.1:{port}/", flush=True)
    http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description="Build the perf site for a local preview."
    )
    parser.add_argument("site", type=Path)
    parser.add_argument("--did", default=DID, help="repo to read runs from")
    parser.add_argument("--pds", help="PDS used when the DID does not resolve")
    parser.add_argument("--serve", type=int, metavar="PORT", help="then serve it")
    args = parser.parse_args()
    print(build_site(args.site, args.did, args.pds))
    if args.serve:
        serve(args.site, args.serve)
