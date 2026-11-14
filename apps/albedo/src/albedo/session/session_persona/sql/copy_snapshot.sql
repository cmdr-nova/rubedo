UPDATE sessions
SET (persona_snapshot, persona_metadata) = (
  SELECT persona_snapshot, persona_metadata FROM sessions WHERE id = :source
)
WHERE id = :target;
