UPDATE webhook_hooks SET moved_to=@url WHERE id=@id AND moved_to IS NULL
