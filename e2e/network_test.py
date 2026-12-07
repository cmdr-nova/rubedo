"""Outbound routes through the `network` settings section: a provider call goes
through the proxy its service resolves to, and fails rather than go direct.

Which route a service resolves to is checked in
apps/albedo/test/albedo/network/route_test.gleam."""

import unittest
import urllib.parse

from harness import Albedo, Provider, exclusive, text
from network_support import TunnelProxy, patch_network


# exclusive: the network section lives in the shared extensions.json
@exclusive
class NetworkTests(unittest.TestCase):
    def start(self, host: str = "provider.invalid") -> None:
        """Serves the profile from `host`, which only a proxy that resolves
        names itself can reach unless it is the provider's own address."""
        self.provider = Provider(lambda _request: text("routed"))
        self.addCleanup(self.provider.close)
        origin = urllib.parse.urlsplit(self.provider.url)
        self.origin = {host: ("127.0.0.1", origin.port)}
        profile = {
            "extension": "openai",
            "baseUrl": self.provider.url.replace("127.0.0.1", host),
            "apiKey": "fixture-key",
            "model": "fixture-model",
            "protocol": "responses",
        }
        self.app = Albedo(self.provider, providers={"fixture": profile})
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def proxy(self, protocol: str = "socks5") -> TunnelProxy:
        proxy = TunnelProxy(protocol, targets=self.origin)
        self.addCleanup(proxy.close)
        return proxy

    def replied(self) -> bool:
        return "routed" in str(self.app.history(self.session))

    def test_a_refusing_proxy_never_falls_back_to_a_direct_call(self) -> None:
        self.start("127.0.0.1")
        connect = self.proxy("http")
        connect.reject = True
        patch_network(
            self.app,
            {"proxies": {"connect": connect.url}, "services": {"openai": "connect"}},
        )
        self.app.prompt(self.session, "hello").close()
        # Retried attempts all go to the proxy; none reach the origin.
        connect.wait_for_requests(2)
        self.assertEqual(self.provider.requests, [])
        connect.reject = False
        self.app.idle(self.session, timeout=60)
        self.assertTrue(self.replied())
        self.assertTrue(self.provider.requests)
