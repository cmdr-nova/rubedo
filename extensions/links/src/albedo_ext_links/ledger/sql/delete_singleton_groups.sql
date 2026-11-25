DELETE FROM workspace_links WHERE grp IN (SELECT grp FROM workspace_links GROUP BY grp HAVING count(*)<2)
