"""Every pairing address the daemon accepts works where it is used.

The daemon decides which web addresses and relays may be saved or used for
one invitation (apps/albedo/src/albedo/lifecycle/pairing.gleam). The CLI
builds the invitation link from the web address with Go's URL parser
(cli/internal/cli/web_pair.go), and the pairing helper registers with the
relay through its own parser (native/iroh/src/lib.rs). An address the daemon
accepts and Go refuses turns an invitation the daemon already made into an
error. A relay the daemon writes in another spelling than the helper reads as
a move in the settings screen. Only running the three parsers on the same
generated addresses catches a disagreement.

Each generated batch goes to the daemon. Every accepted web address must give
a link that opens the same page; every accepted relay that the helper also
accepts must come back from it in the daemon's spelling. The daemon asks the
helper before it saves a relay, so a relay only the helper refuses is not a
disagreement.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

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

    def call(self, cases: list[dict]) -> list:
        assert self._process.stdin is not None and self._process.stdout is not None
        self._process.stdin.write(json.dumps(cases) + "\n")
        self._process.stdin.flush()
        answer = json.loads(self._process.stdout.readline())
        assert isinstance(answer, list) and len(answer) == len(cases)
        return answer

    def close(self) -> None:
        assert self._process.stdin is not None
        self._process.stdin.close()
        self._process.wait(timeout=10)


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
    helper: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.peer = GleamPeer()
        binary = Path(tempfile.mkdtemp(prefix="pairlinkcheck-")) / "pairlinkcheck"
        subprocess.run(
            ["go", "build", "-o", str(binary), "./internal/cli/pairlinkcheck"],
            cwd=ROOT / "cli",
            check=True,
            env=dict(os.environ, CGO_ENABLED="0"),
        )
        cls.links = Helper([str(binary)])
        cls.helper = pairing_helper()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.peer.close()
        cls.links.close()

    @settings(max_examples=hypothesis_profiles.cases(200))
    @given(st.lists(address, min_size=1, max_size=40))
    def test_an_accepted_web_address_gives_a_working_link(
        self, values: list[str]
    ) -> None:
        accepted = self.peer.call(
            "pairing_addresses", "web_address", [{"value": v} for v in values]
        )
        kept = [a for a in accepted if a is not None]
        for value, refusal in zip(
            kept, self.links.call([{"web_url": a} for a in kept])
        ):
            self.assertIsNone(refusal, f"the daemon accepts {value!r}")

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
                if run.returncode == 65:
                    continue
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(
                    run.stdout.strip(), origin, f"{given_!r} from {value!r}"
                )


if __name__ == "__main__":
    unittest.main()
