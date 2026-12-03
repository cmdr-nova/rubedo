-- albedo: script
CREATE TABLE IF NOT EXISTS session_extensions (
  session TEXT NOT NULL,
  name TEXT NOT NULL,
  enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),
  PRIMARY KEY(session,name)
);

-- A consumer binds to one uninterrupted explicit opt-in. The token is
-- allocated on first use and disappears in the transaction that revokes it.
CREATE TABLE IF NOT EXISTS session_extension_grants (
  session TEXT NOT NULL,
  name TEXT NOT NULL,
  token TEXT NOT NULL,
  PRIMARY KEY (session, name),
  FOREIGN KEY (session, name) REFERENCES session_extensions(session, name)
    ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE TRIGGER IF NOT EXISTS session_extension_revoke
AFTER UPDATE OF enabled ON session_extensions WHEN NEW.enabled=0
BEGIN
  DELETE FROM session_extension_grants WHERE session=NEW.session AND name=NEW.name;
END;

-- Preserve delivery across equivalent explicit and inherited choices. The
-- last observed default determines what removing an override means.
CREATE TABLE IF NOT EXISTS session_effective_extension_grants (
  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  token TEXT NOT NULL,
  default_enabled INTEGER NOT NULL CHECK(default_enabled IN (0,1)),
  PRIMARY KEY (session,name)
);
CREATE INDEX IF NOT EXISTS effective_extension_default ON session_effective_extension_grants(name,default_enabled);
CREATE TRIGGER IF NOT EXISTS effective_extension_disable_insert
AFTER INSERT ON session_extensions WHEN NEW.enabled=0
BEGIN
  DELETE FROM session_effective_extension_grants WHERE session=NEW.session AND name=NEW.name;
END;
CREATE TRIGGER IF NOT EXISTS effective_extension_disable_update
AFTER UPDATE OF enabled ON session_extensions WHEN NEW.enabled=0
BEGIN
  DELETE FROM session_effective_extension_grants WHERE session=NEW.session AND name=NEW.name;
END;
CREATE TRIGGER IF NOT EXISTS effective_extension_inherit
AFTER DELETE ON session_extensions
BEGIN
  DELETE FROM session_effective_extension_grants WHERE session=OLD.session AND name=OLD.name AND default_enabled=0;
END;
CREATE TRIGGER IF NOT EXISTS effective_extension_default_off
AFTER UPDATE OF default_enabled ON session_effective_extension_grants
WHEN NEW.default_enabled=0 AND NOT EXISTS (
  SELECT 1 FROM session_extensions WHERE session=NEW.session AND name=NEW.name AND enabled=1
)
BEGIN
  DELETE FROM session_effective_extension_grants WHERE session=NEW.session AND name=NEW.name;
END;

-- The extensions enabled for sessions that make no choice of their own, as
-- the daemon last published them from extensions.json under the settings
-- lock. A writer transaction reads the global default here, never from the
-- settings file, so a default change commits in order with deliveries.
CREATE TABLE IF NOT EXISTS extension_defaults (name TEXT PRIMARY KEY) WITHOUT ROWID;
