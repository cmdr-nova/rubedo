-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET filtered=0,filter=NULL,pending=NULL,next_at=MIN(next_at,@now),truncated=CASE WHEN pending IS NOT NULL AND cursor IS NULL THEN 1 ELSE truncated END
WHERE id=@id AND session=@session
RETURNING id
