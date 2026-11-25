SELECT
-- albedo: include owned_json.sql.inc
FROM kernel_orphans WHERE session=@session AND announced=0
