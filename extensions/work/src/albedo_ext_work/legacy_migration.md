# Recover legacy work items

The workspace-scoped ledger keeps unattributed pre-migration rows under
`__albedo_legacy__`. Workspaces do not read that scope automatically. Assign
only rows whose ownership you establish, leaving uncertain rows in
`__albedo_legacy__`.

## Check applicability and back up

This repair applies after storage migration adds `work.cwd` while rows remain
under `__albedo_legacy__` (introduced in commit
`f06c6b3bff48f0fc1bb19ea39bf858f4d676fd44`). Inspect the schema instead of
guessing from a release number.

1. Identify `ALBEDO_HOME`, stop every process using it, and confirm none remain
   ([daemon ownership guidance](../../../../AGENTS.md#own-private-daemons)).
2. Back up `$ALBEDO_HOME/albedo.sqlite` to a separate protected path:

   ```sh
   test -f "$ALBEDO_HOME/albedo.sqlite" || exit 1
   sqlite3 "$ALBEDO_HOME/albedo.sqlite" ".backup '/safe/path/before-work-repair.sqlite'"
   ```

3. Inspect `work` columns in read-only mode:

   ```sh
   sqlite3 -readonly "$ALBEDO_HOME/albedo.sqlite" 'PRAGMA table_info(work);'
   ```

   If `cwd` is absent, stop and let normal daemon startup run the
   [`cwd` migration](migrations/cwd.gleam), then stop Albedo and take another
   backup before repairing rows. Startup never reassigns legacy rows.

## Inspect and repair selected rows

Use each target session's canonical local path or SSH location string (see
[linked workspaces](../../../../robot-docs/workspaces.md)).

Open the stopped database:

```sh
sqlite3 "$ALBEDO_HOME/albedo.sqlite"
```

List legacy rows and inspect related parent chains (`parent` foreign keys allow
parents in any scope):

```sql
SELECT id, title, cwd, parent FROM work
WHERE cwd = '__albedo_legacy__' ORDER BY id;
```

Inspect a transaction covering selected IDs and their children before updating
(escape single quotes in SQL strings by doubling them):

```sql
BEGIN IMMEDIATE;
SELECT id, title, cwd, parent FROM work
WHERE id IN (12, 13) OR parent IN (12, 13);
```

Verify the rows and relationships, then update inside the same transaction:

```sql
UPDATE work SET cwd = '/absolute/workspace'
WHERE id IN (12, 13) AND cwd = '__albedo_legacy__';
SELECT changes() AS moved_rows;
SELECT id, title, cwd, parent FROM work
WHERE id IN (12, 13) OR parent IN (12, 13);
```

Confirm `moved_rows` matches your selected count. Run `ROLLBACK;` if anything
looks wrong, or `COMMIT;` to apply. Offline edits bypass revision bumps and
notifications in [`ledger.gleam`](ledger.gleam), so keep the daemon stopped
until you finish, and never bulk-assign legacy rows everywhere.

## Verify and recover

Restart Albedo under the same home and verify visibility via `/work` (including
linked workspaces).

If an attribution is wrong, stop all processes using the home, back up the
current database, and prefer another inspected transaction when later changes
must survive. Restoring a whole backup discards unrelated sessions and ledger
edits made since the backup. Never mix a backup main file with another
database's WAL files, and verify restored data before restarting.

[`ledger.gleam`](ledger.gleam) owns the table and visibility.
[Migrations end-to-end tests](../../../../e2e/migrations_test.py) test legacy
isolation and schema migration rather than this manual procedure.
