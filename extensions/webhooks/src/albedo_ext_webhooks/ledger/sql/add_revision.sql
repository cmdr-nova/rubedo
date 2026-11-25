-- albedo: add-columns
ALTER TABLE webhook_permissions ADD COLUMN revision INTEGER NOT NULL DEFAULT 1;
