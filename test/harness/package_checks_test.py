"""test/packages.py decides on its own whether a package's manifest still meets
every Hex requirement, since it stops gleam from resolving versions again. A
misread requirement would let a package build against a version its gleam.toml
refuses, so the matcher is checked against Hex's requirement syntax here.
"""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from packages import satisfies  # noqa: E402


class HexRequirementTest(unittest.TestCase):
    def test_ranges_joined_by_and_bound_both_ends(self):
        self.assertTrue(satisfies("1.0.5", ">= 1.0.0 and < 2.0.0"))
        self.assertTrue(satisfies("0.9.0", ">= 0.9.0 and < 1.0.0"))
        self.assertFalse(satisfies("0.10.1", ">= 0.9.0 and < 0.10.0"))
        self.assertFalse(satisfies("2.0.0", ">= 1.0.0 and < 2.0.0"))

    def test_or_accepts_either_alternative(self):
        self.assertTrue(satisfies("3.1.0", "< 2.0.0 or >= 3.0.0"))
        self.assertFalse(satisfies("2.5.0", "< 2.0.0 or >= 3.0.0"))

    def test_pessimistic_bound_depends_on_whether_the_patch_is_written(self):
        self.assertTrue(satisfies("1.9.0", "~> 1.2"))
        self.assertFalse(satisfies("2.0.0", "~> 1.2"))
        self.assertTrue(satisfies("1.2.9", "~> 1.2.3"))
        self.assertFalse(satisfies("1.3.0", "~> 1.2.3"))

    def test_a_pre_release_sorts_below_its_release(self):
        self.assertFalse(satisfies("1.0.0-rc.1", ">= 1.0.0"))
        self.assertTrue(satisfies("1.0.0-rc.1", "< 1.0.0"))
        self.assertTrue(satisfies("1.0.0-2", "< 1.0.0-rc"))
        self.assertTrue(satisfies("1.0.0-rc.2", "> 1.0.0-rc.1"))

    def test_a_bare_version_is_exact(self):
        self.assertTrue(satisfies("1.0.0", "1.0.0"))
        self.assertTrue(satisfies("1.0.0", "== 1.0.0"))
        self.assertFalse(satisfies("1.0.1", "1.0.0"))


if __name__ == "__main__":
    unittest.main()
