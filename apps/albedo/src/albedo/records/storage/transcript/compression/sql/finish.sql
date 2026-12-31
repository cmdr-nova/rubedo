-- albedo: script
DROP INDEX IF EXISTS transcript_copy_candidates;
DELETE FROM history_compression_passes;
UPDATE history_compression SET choice='done', error=NULL WHERE id=1;
INSERT OR IGNORE INTO migrations(name,applied_at)
VALUES('transcript_sharing',unixepoch()),('cell_packing',unixepoch());
