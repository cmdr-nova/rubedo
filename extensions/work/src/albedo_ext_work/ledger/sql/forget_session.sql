UPDATE work SET parent=NULL,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE parent IN (SELECT id FROM work WHERE session=@session) AND session IS NOT @session
