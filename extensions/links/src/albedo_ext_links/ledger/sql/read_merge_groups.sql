SELECT grp FROM workspace_links WHERE workspace IN (@workspace,@other) ORDER BY workspace=@workspace DESC
