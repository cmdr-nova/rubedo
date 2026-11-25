-- albedo: fragment
AND (instr(lower(COALESCE(s.name,f.name,s.title)),lower(?))>0 OR instr(lower(s.id),lower(?))=1)
