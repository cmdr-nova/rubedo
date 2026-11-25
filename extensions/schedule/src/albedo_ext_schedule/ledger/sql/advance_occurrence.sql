UPDATE schedules SET revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),next_at=@next_at WHERE id=@id AND next_at=@due_at AND revision=@revision RETURNING id
