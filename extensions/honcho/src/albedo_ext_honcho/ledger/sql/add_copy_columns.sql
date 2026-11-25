-- albedo: add-columns
ALTER TABLE honcho_outbox ADD COLUMN copy_remote TEXT NOT NULL DEFAULT '';
ALTER TABLE honcho_outbox ADD COLUMN copy_source TEXT NOT NULL DEFAULT '';
ALTER TABLE honcho_outbox ADD COLUMN copy_receipt TEXT NOT NULL DEFAULT '';
