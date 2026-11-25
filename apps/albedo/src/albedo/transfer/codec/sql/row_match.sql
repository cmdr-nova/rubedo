-- albedo: fragment
-- albedo: slots table, condition
rowid=(SELECT rowid FROM {{table}} WHERE {{condition}} LIMIT 1)
