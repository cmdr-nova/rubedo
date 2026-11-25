DELETE FROM schedules WHERE id=@id AND next_at=@due_at AND revision=@revision RETURNING id
