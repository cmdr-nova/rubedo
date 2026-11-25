-- albedo: add-columns
ALTER TABLE lcm_compaction_node ADD COLUMN voice TEXT NOT NULL DEFAULT 'spec';
ALTER TABLE lcm_compaction_node ADD COLUMN cut_off INTEGER NOT NULL DEFAULT 0;
ALTER TABLE lcm_compaction_node ADD COLUMN written_by INTEGER;
