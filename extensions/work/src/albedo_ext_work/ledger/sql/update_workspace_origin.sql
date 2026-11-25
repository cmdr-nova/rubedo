UPDATE work SET cwd=@to_origin WHERE cwd=@from_workspace OR cwd=@from_path
