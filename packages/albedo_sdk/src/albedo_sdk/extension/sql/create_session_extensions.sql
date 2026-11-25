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
