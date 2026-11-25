SELECT CAST(coalesce((SELECT revision FROM link_revisions WHERE workspace=@workspace),1) AS INTEGER) AS value!
