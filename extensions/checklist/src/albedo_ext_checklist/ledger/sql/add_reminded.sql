-- albedo: add-columns
ALTER TABLE checklist_items ADD COLUMN reminded INTEGER NOT NULL DEFAULT 0 CHECK(reminded IN (0, 1));
