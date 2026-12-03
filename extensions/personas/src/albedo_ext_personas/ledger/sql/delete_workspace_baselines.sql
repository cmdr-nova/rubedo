DELETE FROM persona_file_baselines
WHERE (:workspace != '' AND workspace = :workspace)
   OR (:path != '' AND (workspace = :path OR (:path != '/' AND instr(workspace, :path || '/') = 1)));
