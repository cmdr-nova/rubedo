SELECT id AS id! FROM sessions WHERE cwd=? OR cwd=? OR instr(cwd, ?) = 1 OR desired_workspace=? OR desired_workspace=? OR instr(desired_workspace, ?) = 1
