-- albedo: add-columns
ALTER TABLE photon_replies ADD COLUMN kind TEXT NOT NULL DEFAULT 'text';
