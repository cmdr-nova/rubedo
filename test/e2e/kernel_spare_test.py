"""Fresh spare adoption restores a namespace through the daemon's real link stack."""

from pathlib import Path
import unittest

from harness import Albedo, exclusive
from inspect_support import Inspection


@exclusive
class KernelSpareTests(unittest.TestCase):
    def test_spare_is_single_use_and_restores_definitions(self):
        with Albedo(prepare=lambda app: app.env.update(ALBEDO_INSPECT="1")) as app:
            session = app.session()
            probe = Inspection(
                app, Path(__file__).with_name("albedo_kernel_spare_probe.erl")
            )
            result = probe.call_json(
                "run_json", f'[<<"{session}">>, <<"{app.workspace}">>]'
            )
            self.assertEqual(result["recalled"]["status"], "ok", result)
            self.assertIn("SPARE_OK", result["recalled"]["output"])
            self.assertEqual(result["live_work"], 0)
