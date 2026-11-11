# Files extension

The [Python files plugin](../priv/python/albedo_plugins/files.py) provides
bounded reads, exact edits, directory listings, and searches in the kernel's
environment. Relative paths resolve in that environment's working directory. See
[workspaces](workspaces.md).

A file attached to a chat message reaches the model as a saved path under the
daemon home. The model can read that absolute path with `files.read` or other
kernel code. Attaching adds no plugin API and no sandbox. See
[saved pastes and uploads](kernel-state.md#saved-pastes-and-uploads).

## Read

`files.read(path, start_line=1, end_line=None, limit=None, max_chars=16000)`
returns numbered lines. `limit` counts lines and `max_chars` bounds output. The
maximum character budget is 200,000. If the budget stops the read, the result
identifies where to resume. `files.ls` lists one directory and excludes hidden
entries by default. The implementation is in
[`Files.read` and `Files.ls`](../priv/python/albedo_plugins/files.py).

## Edit

`files.edit` replaces an exact string or applies an ordered list of replacement
pairs. A missing or ambiguous match fails before publication. A list is
evaluated in memory before the file is replaced. `line_hint` can select among
occurrences for a single edit. `files.write` creates or replaces the entire file
and creates parent directories.

[`_snapshot` and `_replace`](../priv/python/albedo_plugins/files.py) compare the
file before replacement and refuse a detected concurrent change. The comparison
and `os.replace` are separate operations, so another writer can still change the
file between them. The temporary file is synced and retains the original mode.

## Search

`files.find` searches contents and `files.paths` searches names. Both return
work that must be awaited. The plugin uses ripgrep when available and has a
Python fallback. `find` excludes hidden and ignored files by default, accepts
literal or regular-expression searches, and returns bounded results. External
search commands run as supervised [jobs](kernel.md) with a 30-second timeout.
See
[`Files.find`, `Files.paths`, and `_run`](../priv/python/albedo_plugins/files.py).

## Credential boundary

`files.read` and content search refuse the configured credentials file, and
search filters that path from results. This is a boundary of those operations,
not a filesystem sandbox. Other processes and operations have their own
permissions. See
[`_secret` and `_refuse_secrets`](../priv/python/albedo_plugins/files.py) and
[settings](settings.md).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [The detached kernel](kernel.md)
- [Workspaces](workspaces.md)
