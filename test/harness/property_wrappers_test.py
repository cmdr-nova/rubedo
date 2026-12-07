"""The wrapper check refuses each way a property test can bypass the gate seed.

A test that calls its property library directly runs a random seed in the gate,
so its CI failure cannot be replayed from the log. This feeds the check one
bypass per language beside the wrapped form it must accept.
"""

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test"))
from property_wrappers import violations  # noqa: E402

REFUSED = {
    "apps/albedo/test/a_test.gleam": "  use x <- qcheck.run(config, gen)\n",
    "cli/internal/a/a_test.go": "\trapid.Check(t, func(t *rapid.T) {})\n",
    "cli/internal/b/b_test.go": 'import "testing/quick"\n',
    "web/scripts/a.test.mjs": "fc.assert(fc.property(fc.nat(), () => true))\n",
    "test/harness/a_test.py": (
        "from hypothesis import given\n@given(st.text())\ndef test_x(s): ...\n"
    ),
    "test/harness/b_test.py": (
        "import hypothesis_profiles\nfrom hypothesis import given, settings\n"
        "@settings(max_examples=50)\n@given(st.text())\ndef test_x(s): ...\n"
    ),
    "test/harness/c_test.py": (
        "import hypothesis_profiles\nfrom hypothesis import given, settings\n"
        "@settings(derandomize=False)\n@given(st.text())\ndef test_x(s): ...\n"
    ),
    "e2e/openapi_unwrapped_test.py": "import schemathesis\n",
    "native/render/src/a.rs": "proptest! {\n    #[test]\n    fn x(a in 0u8..) {}\n}\n",
}

ACCEPTED = {
    "apps/albedo/test/a_test.gleam": "  use x <- albedo_property.run(50, gen)\n",
    "cli/internal/a/a_test.go": "\tproperty.Check(t, func(t *rapid.T) {})\n",
    "web/scripts/a.test.mjs": "check(fc.property(fc.nat(), () => true), 50)\n",
    "test/harness/a_test.py": (
        "import hypothesis_profiles\nfrom hypothesis import given, settings\n"
        "@settings(max_examples=hypothesis_profiles.cases(50))\n"
        "@given(st.text())\ndef test_x(s): ...\n"
    ),
    "e2e/openapi_wrapped_test.py": (
        "import hypothesis_profiles\nimport schemathesis\n"
        "from hypothesis import settings\n"
        "@settings(max_examples=hypothesis_profiles.cases(5))\n"
        "def test_x(): ...\n"
    ),
    "test/harness/d_test.py": "app.settings(database='x.db')\n",
    "native/render/src/a.rs": (
        "proptest! {\n    #![proptest_config(crate::property::config(64))]\n"
        "    #[test]\n    fn x(a in 0u8..) {}\n}\n"
    ),
    "cli/internal/property/property.go": "\trapid.Check(t, body)\n",
}


class PropertyWrappersTest(unittest.TestCase):
    def test_each_bypass_is_refused(self) -> None:
        for path, text in REFUSED.items():
            with self.subTest(path=path):
                self.assertTrue(list(violations(path, text)))

    def test_wrapped_properties_pass(self) -> None:
        for path, text in ACCEPTED.items():
            with self.subTest(path=path):
                self.assertEqual(list(violations(path, text)), [])


if __name__ == "__main__":
    unittest.main()
