"""A fresh home fetches the models.dev catalog on its first boot.

The catalog's parsing, caching, refresh and failure handling are checked in
packages/albedo_models_dev/test and the provider extensions' own tests. Only a
real daemon boot shows the startup fetch being wired: a home with no cached
catalog must fetch one before any client asks for a model list.
"""

import json
import unittest

from harness import Albedo, Provider, exclusive, text, wait_until

MODELS_CATALOG = {
    "fixture": {
        "id": "fixture",
        "name": "Fixture",
        "models": {
            "fixture-model": {"id": "fixture-model", "limit": {"context": 8000}}
        },
    },
}


# exclusive: boots a fresh home whose settings name a loopback catalog
@exclusive
class ModelCatalogWarmTests(unittest.TestCase):
    def test_a_fresh_home_fetches_the_catalog_on_its_first_boot(self) -> None:
        catalog = Provider(lambda _request: text("ok"), catalog=MODELS_CATALOG)
        self.addCleanup(catalog.close)

        def prepare(app: Albedo) -> None:
            app.write_extensions(
                {"models": {"url": catalog.url + "/models.json", "refreshHours": 24}}
            )

        with Albedo(prepare=prepare) as app:
            cached = app.home / "models.json"
            wait_until(cached.exists, 20, "the first boot never fetched the catalog")
            self.assertIn(
                "fixture-model", json.loads(cached.read_text())["fixture"]["models"]
            )


if __name__ == "__main__":
    unittest.main()
