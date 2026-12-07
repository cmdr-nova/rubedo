"""test/packages.py decides on its own whether a package's manifest still meets
every Hex requirement, since it stops gleam from resolving versions again. A
misread requirement would let a package build against a version its gleam.toml
refuses, so the matcher is checked against Hex's requirement syntax here: a
reference written from SemVer 2.0's precedence and Hex's operators decides
generated versions and requirements over a small grid where bounds, patch-less
versions and pre-releases meet.
"""

import sys
import unittest
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from packages import satisfies

PRE = ["", "", "", "-0", "-9", "-10", "-rc", "-rc.9", "-rc.10", "-alpha"]


def precedence(text: str) -> list[Any]:
    """SemVer 2.0 section 11, written out: core numbers, then a release above
    its pre-releases, whose identifiers compare in turn (numbers below words,
    numbers by value, words in ASCII order, a shorter prefix first)."""
    core, _, pre = text.partition("-")
    numbers = [int(part) for part in core.split(".")] + [0]
    key: list[Any] = [tuple(numbers[:3])]
    if not pre:
        return key + [(1,)]
    identifiers = [
        (0, int(part), "") if part.isdigit() else (1, 0, part)
        for part in pre.split(".")
    ]
    return key + [(0,), tuple(identifiers)]


def meets(version: str, operator: str, wanted: str) -> bool:
    have, want = precedence(version), precedence(wanted)
    if operator in ("", "=="):
        return have == want
    if operator == "!=":
        return have != want
    if operator == ">=":
        return have >= want
    if operator == ">":
        return have > want
    if operator == "<=":
        return have <= want
    if operator == "<":
        return have < want
    # ~> x.y.z allows up to the next minor; ~> x.y up to the next major. No
    # pre-release of that bound qualifies, so the core numbers alone decide.
    core = wanted.split("-")[0]
    major, minor = [int(part) for part in core.split(".")][:2]
    bound = (major, minor + 1, 0) if core.count(".") == 2 else (major + 1, 0, 0)
    return have >= want and have[0] < bound


numbers = st.integers(0, 1)
versions = st.builds(
    lambda major, minor, patch, pre: f"{major}.{minor}.{patch}{pre}",
    numbers,
    numbers,
    numbers,
    st.sampled_from(PRE),
)
short = st.builds(lambda major, minor: f"{major}.{minor}", numbers, numbers)


def requirements(version: str) -> st.SearchStrategy[list[list[tuple[str, str]]]]:
    """Alternatives of clauses; half their versions share `version`'s core,
    so pre-releases of one release meet often."""
    core = version.split("-")[0]
    near = st.one_of(versions, st.sampled_from(PRE).map(lambda pre: core + pre))
    clauses = st.one_of(
        st.tuples(st.sampled_from(["", "==", "!=", ">=", ">", "<=", "<"]), near),
        st.tuples(st.just("~>"), st.one_of(near, short)),
    )
    return st.lists(st.lists(clauses, min_size=1, max_size=2), min_size=1, max_size=2)


cases = versions.flatmap(
    lambda version: st.tuples(st.just(version), requirements(version))
)


class HexRequirementTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(400))
    @given(cases, st.sampled_from([" or ", " || "]))
    def test_a_version_meets_a_requirement_as_hex_reads_it(
        self, case: tuple[str, list[list[tuple[str, str]]]], joiner: str
    ) -> None:
        version, alternatives = case
        text = joiner.join(
            " and ".join(f"{operator} {wanted}".strip() for operator, wanted in clauses)
            for clauses in alternatives
        )
        expected = any(
            all(meets(version, operator, wanted) for operator, wanted in clauses)
            for clauses in alternatives
        )
        self.assertEqual(satisfies(version, text), expected, text)


if __name__ == "__main__":
    unittest.main()
