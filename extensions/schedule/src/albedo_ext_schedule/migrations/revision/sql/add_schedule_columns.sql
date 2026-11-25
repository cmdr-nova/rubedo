-- albedo: add-columns
ALTER TABLE schedules ADD COLUMN revision INTEGER NOT NULL DEFAULT 1;
ALTER TABLE schedules ADD COLUMN created_at TEXT;
ALTER TABLE schedules ADD COLUMN updated_at TEXT;
