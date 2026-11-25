UPDATE workspace_links SET grp=@grp,linked_at=min(linked_at,@linked_at) WHERE workspace=@workspace
