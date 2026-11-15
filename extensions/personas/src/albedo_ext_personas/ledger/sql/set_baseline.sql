INSERT INTO persona_file_baselines(workspace,id,revision,source)
VALUES(:workspace,:id,:revision,:source)
ON CONFLICT(workspace,id) DO UPDATE SET revision=excluded.revision,source=excluded.source;
