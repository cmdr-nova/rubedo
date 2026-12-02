SELECT CAST(count(*) AS INTEGER) AS "total!" FROM question_sets WHERE session = @session AND status = 'open'
