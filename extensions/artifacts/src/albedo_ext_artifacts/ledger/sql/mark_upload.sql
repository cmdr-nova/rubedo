-- albedo: binds hash:TEXT
INSERT INTO artifact_uploads(hash,at) VALUES(@hash,@now) ON CONFLICT(hash) DO UPDATE SET at=excluded.at
