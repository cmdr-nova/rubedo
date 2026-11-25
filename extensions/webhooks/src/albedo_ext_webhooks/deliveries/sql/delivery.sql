-- returns: DeliveryRow
SELECT id AS id!,hook,name,session,body FROM webhook_deliveries WHERE id=@id AND session=@session
