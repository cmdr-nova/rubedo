-- albedo: add-columns
ALTER TABLE question_sets ADD COLUMN settled_via TEXT NOT NULL DEFAULT '';
