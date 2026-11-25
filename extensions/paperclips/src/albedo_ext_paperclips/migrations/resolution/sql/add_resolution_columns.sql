-- albedo: add-columns
ALTER TABLE paperclips ADD COLUMN resolution TEXT NOT NULL DEFAULT '';
ALTER TABLE paperclips ADD COLUMN resolved_by TEXT;
