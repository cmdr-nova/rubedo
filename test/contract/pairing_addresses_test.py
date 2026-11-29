"""Every pairing address the daemon accepts works where it is used.

The daemon decides which web addresses and relays may be saved or used for
one invitation (apps/albedo/src/albedo/lifecycle/pairing.gleam), and asks the
pairing helper's parser about each one it accepts
(apps/albedo/src/albedo/lifecycle/iroh_relay.gleam). The CLI builds the
invitation link from the web address with Go's URL parser
(cli/internal/cli/web_pair.go), a browser opens that link with its own parser,
and the pairing helper registers with the relay through its parser
(native/iroh/src/lib.rs). An address the daemon accepts and Go or a browser
refuses turns an invitation the daemon already made into one that cannot be
opened. A relay the daemon writes in another spelling than the helper reads
as a move in the settings screen. Only running the parsers on the same
generated addresses catches a disagreement.

Each generated batch goes to the daemon. Every accepted web address must give
a link that Go reads back and that every browser engine that started opens as
the same page (test/contract/pairing_browsers.mjs). Every accepted relay must
come back from the helper in the daemon's spelling. The helper may refuse an
address the daemon's policy accepts only for a malformed `xn--` label, which
the policy cannot judge, so a helper that refuses more fails the test.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent))

import hypothesis_profiles  # noqa: E402,F401
from hypothesis import given, settings, strategies as st  # noqa: E402

from support import GleamPeer  # noqa: E402

LABELS = [
    "example",
    "a",
    "relay-1",
    "ABC",
    "xn--bcher-kva",
    "XN--BCHER-KVA",
    "xn--0",
    "xn--",
    "xn--a-ecp",
    "1",
    "0",
    "255",
    "256",
    "08",
    "0x1",
    "-a",
    "a-",
    "",
    "localhost",
]
HOSTS = [
    "127.0.0.1",
    "127.0.0.1.",
    "1.2.3.4",
    "1.2.3.4.",
    "localhost",
    "[::1]",
    "1.2.3.08",
    "a.1.",
]
PATHS = [
    "",
    "/",
    "/x",
    "//",
    "/a/b",
    "/%2e",
    "/%",
    "/%2",
    "/%zz",
    "/a%2Fb",
    "/%E2%82%AC",
    "/a b",
    "/é",
    "/a|b",
    "/{x}",
    "/a^b",
    "/a\\b",
    "/a'b",
    '/a"b',
    "/a<b>",
    "/a`b",
    "/;a=b",
    "/a:b",
    "/a@b",
]
QUERIES = ["", "", "?", "?a=b", "?a=%", "?a b", "?é", "?a=%zz", "?[x]"]

host = st.one_of(
    st.tuples(
        st.lists(st.sampled_from(LABELS), min_size=1, max_size=4),
        st.sampled_from(["", "", "."]),
    ).map(lambda parts: ".".join(parts[0]) + parts[1]),
    st.sampled_from(HOSTS),
)
port = st.one_of(
    st.just(""),
    st.integers(-1, 70_000).map(lambda value: f":{value}"),
    st.sampled_from([":443", ":0443", ":", ":abc"]),
)
address = st.tuples(
    st.sampled_from(["https://", "https://", "http://", "HTTPS://", "Https://"]),
    st.sampled_from(["", "", "", "u@"]),
    host,
    port,
    st.sampled_from(PATHS),
    st.sampled_from(QUERIES),
    st.sampled_from(["", "", "", "#", "#x"]),
).map("".join)

relay = st.tuples(
    st.sampled_from(["https://", "https://", "https://", "HTTPS://", "http://"]),
    st.sampled_from(["", "", "", "", "u@"]),
    host,
    port,
    st.sampled_from(["", "/", "/", "//", "/x"]),
    st.sampled_from(["", "", "", "", "?"]),
).map("".join)


class Helper:
    """A long-lived process answering one JSON batch per line."""

    def __init__(self, args: list[str]) -> None:
        self._process = subprocess.Popen(
            args, cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        )

    def line(self) -> object:
        assert self._process.stdout is not None
        return json.loads(self._process.stdout.readline())

    def call(self, cases: list[dict]) -> list:
        assert self._process.stdin is not None
        self._process.stdin.write(json.dumps(cases) + "\n")
        self._process.stdin.flush()
        answer = self.line()
        assert isinstance(answer, list) and len(answer) == len(cases)
        return answer

    def close(self) -> None:
        assert self._process.stdin is not None
        self._process.stdin.close()
        try:
            self._process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            self._process.kill()
            self._process.wait()


def a_label_host(value: str) -> bool:
    """Whether a label of the host in `value` is an IDNA A-label."""
    try:
        host = urlsplit(value).hostname or value
    except ValueError:
        host = value
    return any(label.lower().startswith("xn--") for label in host.split("."))


def pairing_helper() -> str:
    """`ALBEDO_IROH_BIN`, which the gate builds, or a fresh debug build."""
    if path := os.environ.get("ALBEDO_IROH_BIN"):
        return path
    manifest = ROOT / "native" / "iroh" / "Cargo.toml"
    subprocess.run(
        [
            "cargo",
            "build",
            "--quiet",
            "--locked",
            "--manifest-path",
            str(manifest),
            "--bin",
            "albedo-iroh",
        ],
        check=True,
    )
    return str(ROOT / "native" / "iroh" / "target" / "debug" / "albedo-iroh")


class PairingAddressesTest(unittest.TestCase):
    peer: GleamPeer
    links: Helper
    browsers: Helper | None
    engines: list[str]
    helper: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.helper = pairing_helper()
        # The peer asks the helper as the daemon does.
        os.environ.setdefault("ALBEDO_IROH_BIN", cls.helper)
        cls.peer = GleamPeer()
        cls.addClassCleanup(cls.peer.close)
        build = tempfile.TemporaryDirectory(prefix="pairlinkcheck-")
        cls.addClassCleanup(build.cleanup)
        binary = Path(build.name) / "pairlinkcheck"
        subprocess.run(
            ["go", "build", "-o", str(binary), "./internal/cli/pairlinkcheck"],
            cwd=ROOT / "cli",
            check=True,
            env=dict(os.environ, CGO_ENABLED="0"),
        )
        cls.links = Helper([str(binary)])
        cls.addClassCleanup(cls.links.close)
        cls.browsers, cls.engines = None, []
        if not os.environ.get("PLAYWRIGHT_MODULE"):
            print(
                "pairing_addresses: PLAYWRIGHT_MODULE is unset, so no browser "
                "opens the links; run inside nix develop",
                file=sys.stderr,
            )
            return
        cls.browsers = Helper(["node", str(HERE / "pairing_browsers.mjs")])
        cls.addClassCleanup(cls.browsers.close)
        started = cls.browsers.line()
        assert isinstance(started, dict)
        cls.engines = started["engines"]
        for engine, reason in started["skipped"].items():
            print(
                f"pairing_addresses: {engine} did not start, so it does not "
                f"open the links ({reason}). Set PLAYWRIGHT_BROWSERS_PATH to "
                "the Playwright browsers to include it.",
                file=sys.stderr,
            )
        print(
            f"pairing_addresses: links opened in {', '.join(cls.engines) or 'no browser'}",
            file=sys.stderr,
        )

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(st.lists(address, min_size=1, max_size=40))
    def test_an_accepted_web_address_gives_a_working_link(
        self, values: list[str]
    ) -> None:
        cases: list[object] = [{"value": v} for v in values]
        policy = self.peer.call("pairing_addresses", "web_address", cases)
        accepted = self.peer.call("pairing_addresses", "web_address_checked", cases)
        for value, allowed, chosen in zip(values, policy, accepted):
            if allowed is None:
                self.assertIsNone(chosen, value)
            elif chosen is None:
                # Only the helper's IDNA check refuses what the policy allows.
                self.assertTrue(a_label_host(value), f"the daemon refuses {value!r}")
            else:
                self.assertEqual(chosen, allowed, value)
        kept = [a for a in accepted if isinstance(a, str)]
        links = self.links.call([{"web_url": a} for a in kept])
        for value, link in zip(kept, links):
            self.assertNotIn("error", link, f"the daemon accepts {value!r}")
        if self.browsers is None or not kept:
            return
        opened = self.browsers.call(
            [
                {"link": link["link"], "page": value, "invitation": link["invitation"]}
                for value, link in zip(kept, links)
            ]
        )
        for value, engines in zip(kept, opened):
            for engine, reason in engines.items():
                self.assertIsNone(reason, f"{engine} cannot open {value!r}")

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(st.lists(relay, min_size=1, max_size=20))
    def test_the_helper_reads_an_accepted_relay_in_the_daemon_spelling(
        self, values: list[str]
    ) -> None:
        accepted = self.peer.call(
            "pairing_addresses", "relay_origin", [{"value": v} for v in values]
        )
        for value, origin in zip(values, accepted):
            if origin is None:
                continue
            assert isinstance(origin, str)
            for given_ in (value, origin):
                run = subprocess.run(
                    [self.helper, "relay", given_], capture_output=True, text=True
                )
                if run.returncode == 65 and a_label_host(given_):
                    continue
                self.assertEqual(run.returncode, 0, f"{given_!r}: {run.stderr}")
                self.assertEqual(
                    run.stdout.strip(), origin, f"{given_!r} from {value!r}"
                )

    def test_the_helper_accepts_the_default_addresses(self) -> None:
        """A helper that refuses everything would pass the properties above
        only for want of an accepted case."""
        for op, value in [
            ("web_address_checked", "https://app.albedo.sh"),
            ("relay_origin", "https://use1-1.relay.n0.iroh.link/"),
        ]:
            [accepted] = self.peer.call("pairing_addresses", op, [{"value": value}])
            self.assertEqual(accepted, value)
        run = subprocess.run(
            [self.helper, "relay", "https://use1-1.relay.n0.iroh.link/"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(run.returncode, 0, run.stderr)


if __name__ == "__main__":
    unittest.main()
