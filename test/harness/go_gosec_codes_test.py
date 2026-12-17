"""The gosec code check refuses unnumbered suppressions and skips vendored code.

Every first-party `//nolint:gosec` directive in `cli/` must document its
`G###` rule ID so reviewers can see which finding is suppressed. These tests
cover single and comma-separated linter lists, string/comment non-directives,
and skipping `vendor/` and `third_party/` trees.
"""

from pathlib import Path

import pytest

from checks.go_gosec_codes import check_tree, main, violations

REFUSED = [
    ("bare-gosec", "x := f() //nolint:gosec\n"),
    ("reason-without-code", "x := f() //nolint:gosec // trusted path\n"),
    ("comma-list-first", "x := f() //nolint:gosec,revive // trusted path\n"),
    ("comma-list-second", "x := f() //nolint:errcheck, gosec // trusted path\n"),
    ("leading-space", "// nolint:gosec // trusted path\n"),
    ("too-short-code", "x := f() //nolint:gosec // G30: trusted path\n"),
    ("too-long-code", "x := f() //nolint:gosec // G3040: trusted path\n"),
    ("embedded-code", "x := f() //nolint:gosec // fooG304bar: trusted path\n"),
    ("missing-explanation-slashes", "x := f() //nolint:gosec G304\n"),
]

ACCEPTED = [
    ("single-code", "x := f() //nolint:gosec // G304: trusted path\n"),
    ("multiple-codes", "x := f() //nolint:gosec // G304, G703: trusted path\n"),
    (
        "comma-list-with-code",
        "x := f() //nolint:errcheck,gosec // G204: fixed command\n",
    ),
    (
        "leading-space-with-code",
        "// nolint: errcheck, gosec // G115: bounded conversion\n",
    ),
    ("other-linter", "x := f() //nolint:revive // explains gosec elsewhere\n"),
    ("similar-linter-name", "x := f() //nolint:mygosec // unrelated linter\n"),
    ("prose-comment", "// explains why //nolint:gosec is avoided\n"),
    ("double-quoted-string", 'const s = "//nolint:gosec // no code"\n'),
    ("raw-string", "const s = `\n//nolint:gosec // no code\n`\n"),
    ("block-comment", "/* //nolint:gosec */\n"),
]


@pytest.mark.parametrize(("name", "source"), REFUSED)
def test_refuses_unnumbered_gosec_suppressions(name: str, source: str) -> None:
    found = list(violations(f"{name}.go", source))
    assert len(found) == 1
    assert f"{name}.go:1:" in found[0]


@pytest.mark.parametrize(("name", "source"), ACCEPTED)
def test_accepts_numbered_and_non_gosec_lines(name: str, source: str) -> None:
    assert list(violations(f"{name}.go", source)) == []


def test_reports_exact_line_number_after_multiline_raw_string() -> None:
    source = (
        "package p\n"
        "const raw = `\n//nolint:gosec\n`\n"
        "var x = f() //nolint:gosec // missing id\n"
    )
    assert list(violations("sample.go", source)) == [
        "sample.go:5: //nolint:gosec must name a G### rule ID in its explanation"
    ]


def test_check_tree_skips_vendor_and_third_party(tmp_path: Path) -> None:
    first_party = tmp_path / "internal" / "pkg"
    vendored = tmp_path / "vendor" / "dep"
    third_party = tmp_path / "third_party" / "lib"
    for directory in (first_party, vendored, third_party):
        directory.mkdir(parents=True)

    (first_party / "ok.go").write_text(
        "package pkg\nvar a = f() //nolint:gosec // G304: ok\n", encoding="utf-8"
    )
    (vendored / "v.go").write_text(
        "package dep\nvar b = f() //nolint:gosec\n", encoding="utf-8"
    )
    (third_party / "t.go").write_text(
        "package lib\nvar c = f() //nolint:errcheck,gosec\n", encoding="utf-8"
    )

    assert check_tree(tmp_path) == []
    assert main([str(tmp_path)]) == 0

    (first_party / "bad.go").write_text(
        "package pkg\nvar d = f() //nolint:gosec // missing id\n", encoding="utf-8"
    )
    assert check_tree(tmp_path) == [
        (
            "internal/pkg/bad.go:2: //nolint:gosec must name a G### rule ID "
            "in its explanation"
        )
    ]
    assert main([str(tmp_path)]) == 1
