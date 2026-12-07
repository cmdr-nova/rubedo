"""The daemon's listener admits extension routes as it admits its own: a
request without the daemon's token is refused before the extension sees it,
and a body over the route's declared limit is refused before it is read.

That admission lives in the listener (`lifecycle/server.gleam`), so only a
real daemon over HTTP has it. Representation, query, and body validation
after admission are `albedo_sdk/http_api`'s, tested in its package.
"""

import unittest
import urllib.error
from urllib.parse import urlencode

from harness import Albedo, Provider, text


class ExtensionServiceTests(unittest.TestCase):
    def test_extension_routes_require_the_token_and_their_body_limit(self) -> None:
        provider = Provider(lambda _: text("unused"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            workspace = urlencode({"workspace": str(app.workspace)})
            session = app.session()
            routes = [
                (f"/extensions/work/items?{workspace}", 65_536),
                (f"/extensions/schedule/jobs?session_id={session}", 65_536),
                (f"/extensions/run/sessions/{session}/jobs", 1024),
                ("/extensions/web-search/providers", 4096),
            ]
            for route, body_limit in routes:
                with self.subTest(route=route):
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        app.api(route, headers={"Authorization": "Bearer invalid"})
                    self.assertEqual(caught.exception.code, 401)
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        app.api(route, {"title": "x" * body_limit}, method="POST")
                    self.assertEqual(caught.exception.code, 413)
