DELETE FROM schedules WHERE id=@id AND session=@session RETURNING CAST(1 AS INTEGER) AS "present!"
