-- albedo: add-columns
ALTER TABLE lcm_pending_memory ADD COLUMN cut_off INTEGER NOT NULL DEFAULT 0;
ALTER TABLE lcm_pending_memory ADD COLUMN written_by INTEGER;
