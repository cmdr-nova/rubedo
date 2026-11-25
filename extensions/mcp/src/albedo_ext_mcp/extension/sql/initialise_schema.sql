-- albedo: script
CREATE TABLE IF NOT EXISTS mcp_catalogues(server TEXT PRIMARY KEY,fingerprint TEXT NOT NULL,catalogue BLOB NOT NULL);
