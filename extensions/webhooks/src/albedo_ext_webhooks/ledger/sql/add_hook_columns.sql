-- albedo: add-columns
ALTER TABLE webhook_hooks ADD COLUMN moved_to TEXT;
ALTER TABLE webhook_hooks ADD COLUMN moved_noted INTEGER NOT NULL DEFAULT 0;
