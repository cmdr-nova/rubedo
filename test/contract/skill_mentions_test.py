"""The composers offer skill completion exactly where the daemon reads a mention.

The daemon activates a skill named `$name` in prose
(packages/albedo_sdk/src/albedo_sdk/skills/mentions.gleam). The TUI
(cli/internal/tui/skill_mentions.go) and the web client
(web/src/lib/skill-mentions.ts) each re-implement where a `$` starts a
mention, to offer completion while it is typed. A composer that disagrees
offers a name the daemon then ignores, or offers none where it would load one.
The three are different languages, and Go counts runes where TypeScript counts
UTF-16 units, so only running all three on the same drafts catches a
disagreement.

Each generated draft ends where the cursor is. The oracle completes the typed
name with a suffix no draft contains and asks the daemon's parser whether the
completed name is a mention; both composers must offer completion exactly
then, with the typed prefix and the mention's span in their own units.
"""

import contextlib
import os
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from hypothesis import given, settings
from hypothesis import strategies as st
from support import GleamPeer, LinePeer, shared

import hypothesis_profiles

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]

# No piece contains these, so a completed name is new to every draft.
COMPLETION = "QZ"
NAME = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")

INLINE = [
    "$",
    "$re",
    "$$",
    "\\",
    "\\$",
    "\\`",
    "`",
    "`",
    "``",
    "```",
    " ",
    " ",
    "re",
    "word",
    "price",
    '"',
    "*",
    "**",
    "_",
    "—",
    "(",
    "é",
    "e\u0301",
    "😀",
    "𝄞",
    "中",
]
INDENTS = ["", "", "", " ", "   ", "    ", "\t", "  \t"]
FENCES = ["```", "~~~", "````", "```py", "~~~ x", "``", "~~", "```  "]
MENTIONS = ["$", "$r", "$re", "$r-e_1", " $re", "`$re", "\\$re", "$$re", "x$re"]

prose = st.lists(st.sampled_from(INLINE), max_size=6).map("".join)
line = st.one_of(
    st.tuples(st.sampled_from(INDENTS), st.sampled_from(FENCES)).map("".join),
    st.tuples(st.sampled_from(INDENTS), prose).map("".join),
)
# Earlier lines, then the line the cursor ends: its indent, prose that may
# open or close inline code, and a typed mention.
drafts = st.tuples(
    st.lists(line, max_size=5),
    st.sampled_from(INDENTS),
    prose,
    st.sampled_from(MENTIONS),
).map(lambda parts: "\n".join([*parts[0], parts[1] + parts[2] + parts[3]]))


def utf16(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


@dataclass
class Peers:
    gleam: GleamPeer
    tui: LinePeer
    web: LinePeer


def start(stack: contextlib.ExitStack) -> Peers:
    gleam = stack.enter_context(GleamPeer())
    build = stack.enter_context(tempfile.TemporaryDirectory(prefix="mentioncheck-"))
    binary = Path(build) / "mentioncheck"
    subprocess.run(  # noqa: S603
        ["go", "build", "-o", str(binary), "./internal/tui/mentioncheck"],  # noqa: S607
        cwd=ROOT / "cli",
        check=True,
        env=dict(os.environ, CGO_ENABLED="0"),
    )
    tui = LinePeer([str(binary)], ROOT)
    stack.callback(tui.close)
    web = LinePeer(["node", "web/scripts/skill-mentions-check.mjs"], ROOT)
    stack.callback(web.close)
    return Peers(gleam, tui, web)


peers = shared(start)


@settings(max_examples=hypothesis_profiles.cases(200))
@given(st.lists(drafts, min_size=1, max_size=40))
def test_composers_offer_completion_where_the_daemon_reads_a_mention(
    texts: list[str],
) -> None:
    names = peers().gleam.call(
        "skill_mentions", "names", [{"text": t + COMPLETION} for t in texts]
    )
    tui = peers().tui.call([{"text": t, "cursor": len(t)} for t in texts])
    web = peers().web.call([{"text": t, "cursor": utf16(t)} for t in texts])
    for text, read, offered_tui, offered_web in zip(
        texts, names, tui, web, strict=True
    ):
        assert isinstance(read, list)
        typed = len(text) - len(text.rstrip("".join(NAME)))
        prefix = text[len(text) - typed :]
        dollar = len(text) - typed - 1
        mention = dollar >= 0 and text[dollar] == "$" and prefix + COMPLETION in read
        if not mention:
            assert offered_tui is None, f"TUI offered in {text!r}; daemon reads {read}"
            assert offered_web is None, f"web offered in {text!r}; daemon reads {read}"
            continue
        assert offered_tui == {
            "prefix": prefix,
            "start": dollar,
            "end": len(text),
        }, f"TUI in {text!r}"
        assert offered_web == {
            "prefix": prefix,
            "start": utf16(text[:dollar]),
            "end": utf16(text),
        }, f"web in {text!r}"
