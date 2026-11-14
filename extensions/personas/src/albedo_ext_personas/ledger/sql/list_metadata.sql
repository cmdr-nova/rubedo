SELECT d.metadata FROM persona_heads h
JOIN persona_definitions d USING(workspace,id,revision)
WHERE h.archived = 0 AND (
  h.workspace = :workspace OR (
    h.workspace = '' AND NOT EXISTS (
      SELECT 1 FROM persona_heads p
      WHERE p.workspace = :workspace AND p.id = h.id AND p.archived = 0
    )
  )
)
ORDER BY h.id LIMIT 201;
