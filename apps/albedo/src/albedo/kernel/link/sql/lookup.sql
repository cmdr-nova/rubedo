-- returns: KernelRow
SELECT
-- albedo: include kernel_row_columns.sql.inc
-- albedo: include owned_json.sql.inc
FROM kernel_links WHERE session=@session
