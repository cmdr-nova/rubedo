-- returns: FactsRow
-- albedo: binds since:INTEGER, until:INTEGER
-- albedo: columns checked:INTEGER
SELECT COUNT(*) AS checked FROM checklist_items
WHERE done = 1 AND created_at >= strftime('%Y-%m-%dT%H:%M:%fZ', @since / 1000.0, 'unixepoch') AND created_at < strftime('%Y-%m-%dT%H:%M:%fZ', @until / 1000.0, 'unixepoch');
