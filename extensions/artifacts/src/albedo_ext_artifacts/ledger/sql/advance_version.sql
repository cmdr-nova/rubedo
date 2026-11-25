-- albedo: binds title:TEXT?
UPDATE artifacts SET version=@version,title=COALESCE(@title,title),updated_at=@now WHERE id=@id
