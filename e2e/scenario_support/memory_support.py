"""Where the memory extension keeps a workspace's files on the daemon host.

Mirrors `files.slug` in extensions/memory/src/albedo_ext_memory/files.gleam, so
a test can read what a session wrote without asking the daemon."""

import hashlib
import re
from pathlib import Path


def memory_dir(home: Path, workspace: str) -> Path:
    """The workspace's directory under `home/memories/.v2`: up to 180
    characters of its punctuation-free name, `-`, and 16 hex digits of the
    SHA-256 of the workspace exactly as the session names it."""
    digest = hashlib.sha256(workspace.encode()).hexdigest()[:16]
    prefix = re.sub(r"[^A-Za-z0-9]", "-", workspace)[:180]
    return home / "memories" / ".v2" / f"{prefix or 'workspace'}-{digest}"
