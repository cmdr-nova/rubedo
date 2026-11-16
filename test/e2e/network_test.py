"""Outbound routes through the `network` settings section: provider calls go
through the proxy a service resolves to, and fail rather than go direct."""

import unittest
import urllib.parse

from harness import Albedo, Provider, exclusive, text
from network_support import TunnelProxy, patch_network


# exclusive: the network section lives in the shared extensions.json
@exclusive
class NetworkTests(unittest.TestCase):
    def start(self, host="provider.invalid"):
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

    def proxy(self, protocol="socks5"):
        proxy = TunnelProxy(protocol, targets=self.origin)
        self.addCleanup(proxy.close)
        return proxy

    def turn(self, prompt="hello"):
        self.app.prompt(self.session, prompt).close()
        return self.app.idle(self.session)

    def replied(self):
        return "routed" in str(self.app.history(self.session))

    def test_the_default_proxy_carries_provider_calls_and_resolves_their_host(self):
        self.start()
        socks = self.proxy()
        patch_network(
            self.app,
            {"proxies": {"tunnel": socks.url}, "services": {"default": "tunnel"}},
        )
        self.turn()
        self.assertTrue(self.replied())
        self.assertIn("provider.invalid", {host for host, _port in socks.requests})
        self.assertTrue(self.provider.requests)

    def test_a_refusing_proxy_never_falls_back_to_a_direct_call(self):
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

    def test_direct_on_a_service_overrides_the_default_proxy(self):
        self.start("127.0.0.1")
        refusing = self.proxy()
        refusing.reject = True
        patch_network(
            self.app,
            {
                "proxies": {"refusing": refusing.url},
                "services": {"default": "refusing", "openai": "direct"},
            },
        )
        self.turn()
        self.assertTrue(self.replied())
        self.assertEqual(refusing.requests, [])

    def test_a_named_proxy_on_a_profile_overrides_its_service_route(self):
        self.start()
        socks = self.proxy()
        refusing = self.proxy()
        refusing.reject = True
        patch_network(
            self.app,
            {
                "proxies": {"tunnel": socks.url, "refusing": refusing.url},
                "services": {"openai": "refusing"},
                "profiles": {"fixture": "tunnel"},
            },
        )
        self.turn()
        self.assertTrue(self.replied())
        self.assertIn("provider.invalid", {host for host, _port in socks.requests})
