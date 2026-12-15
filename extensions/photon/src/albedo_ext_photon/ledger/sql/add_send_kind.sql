-- albedo: add-columns
ALTER TABLE photon_sends ADD COLUMN kind TEXT NOT NULL DEFAULT 'text';
