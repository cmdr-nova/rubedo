SELECT d.definition, h.archived FROM persona_heads h JOIN persona_definitions d USING(workspace,id,revision)
WHERE h.workspace = :workspace AND h.id = :id;
