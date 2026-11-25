SELECT payload AS payload! FROM cells
WHERE session=@session AND
-- albedo: include stored_image_payload.sql.inc
