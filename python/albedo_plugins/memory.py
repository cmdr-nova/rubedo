"""Project-scoped Markdown memory with literal and full-text recall.

The files live on the daemon's machine, wherever this kernel runs, and every
call goes through the memory host route. Reads of a linked workspace's memory
come back with it; writes always land in this workspace's own.
"""

import re
import time
from collections.abc import Callable
from contextlib import closing

from albedo_api import PythonApi, Text
from albedo_file_values import Rows


class Memory:
    def __init__(self, host: Callable[[str, dict[str, object]], object]) -> None:
        self._host = host

    def _host_str(self, method: str, args: dict[str, object]) -> str:
        reply = self._host(method, args)
        if not isinstance(reply, str):
            raise TypeError(f"expected str from {method}, got {type(reply).__name__}")
        return reply

    def read(self, max_chars: int = 16000) -> Text:
        if not 0 < max_chars <= 200_000:
            raise ValueError("0 < max_chars <= 200000")
        content = self._host_str("memory.read", {})
        suffix = (
            "\n[truncated; raise max_chars to read more]"
            if len(content) > max_chars
            else ""
        )
        return Text(content[:max_chars] + suffix)

    def save(self, text: str) -> Text:
        """Atomically replace curated memory."""
        return Text(self._host_str("memory.save", {"text": text}))

    def append(self, text: str) -> Text:
        return Text(self._host_str("memory.append", {"text": text}))

    def journal(self, text: str) -> Text:
        day = time.strftime("%Y-%m-%d")
        return Text(self._host_str("memory.journal", {"date": day, "text": text}))

    def _documents(self) -> tuple[list[tuple[str, str]], bool]:
        """(name, text) for every memory and journal file this workspace
        reads; a linked workspace's names lead with it."""
        answer = self._host("memory.documents", {})
        if not isinstance(answer, dict):
            raise TypeError(
                f"expected dict from memory.documents, got {type(answer).__name__}"
            )
        documents = answer["documents"]
        if not isinstance(documents, list):
            raise TypeError("malformed memory.documents reply")
        named: list[tuple[str, str]] = []
        for document in documents:
            if not isinstance(document, dict):
                raise TypeError("malformed memory document entry")
            path = document["path"]
            workspace = document["workspace"]
            text = document["text"]
            if (
                not isinstance(path, str)
                or not isinstance(workspace, str)
                or not isinstance(text, str)
            ):
                raise TypeError("malformed memory document entry")
            name = path if workspace == answer["own"] else f"[{workspace}] {path}"
            named.append((name, text))
        return named, bool(answer["truncated"])

    def grep(self, term: str, limit: int = 20) -> Rows:
        if not term or not 1 <= limit <= 100:
            raise ValueError("term must be nonempty and 1 <= limit <= 100")
        documents, cut = self._documents()
        folded_term = term.casefold()
        matches = []
        for name, content in documents:
            for number, line in enumerate(content.splitlines(), 1):
                if folded_term in line.casefold():
                    matches.append(f"{name}:{number}: {line[:500]}")
                    if len(matches) == limit:
                        return Rows(matches, truncated=True)
        return Rows(matches, truncated=cut)

    def search(self, query: str, limit: int = 20) -> Rows:
        """FTS5 ranks paragraphs, including multiline entries, without a stale index."""
        if not query.strip() or not 1 <= limit <= 100:
            raise ValueError("query must be nonempty and 1 <= limit <= 100")
        import sqlite3  # only search needs it; not worth every kernel's boot

        documents, cut = self._documents()
        with closing(sqlite3.connect(":memory:")) as db, db:
            db.execute(
                "CREATE VIRTUAL TABLE notes "
                "USING fts5(path UNINDEXED, line UNINDEXED, body)"
            )
            for name, content in documents:
                for match in re.finditer(
                    r"(?s)\S.*?(?=\n[ \t]*\n|\s*\Z)", content, re.S
                ):
                    line = content.count("\n", 0, match.start()) + 1
                    db.execute(
                        "INSERT INTO notes VALUES (?, ?, ?)",
                        (name, line, match.group()[:100_000]),
                    )
            try:
                rows = db.execute(
                    "SELECT path, line, snippet(notes, 2, '[', ']', '…', 16) "
                    "FROM notes WHERE notes MATCH ? ORDER BY rank LIMIT ?",
                    (query, limit),
                ).fetchall()
            except sqlite3.OperationalError as exc:
                raise ValueError(f"invalid full-text query: {exc}") from exc
        return Rows(
            (
                f"{path}:{line}: {snippet.replace(chr(10), ' ')[:500]}"
                for path, line, snippet in rows
            ),
            truncated=cut,
        )


def setup(api: PythonApi) -> dict[str, object]:
    if api.host_now is None:
        raise RuntimeError("this host cannot answer synchronous memory calls")
    return {"memory": Memory(api.host_now)}
