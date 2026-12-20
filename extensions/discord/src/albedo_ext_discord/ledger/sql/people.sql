-- returns: PersonRow
-- albedo: columns user_id:TEXT, name:TEXT?, added_at:INTEGER, dm:INTEGER, instructions:INTEGER
SELECT user_id,max(name) AS name,min(added_at) AS added_at,max(dm) AS dm,max(instructions) AS instructions FROM (
 SELECT user_id,name,added_at,1 AS dm,0 AS instructions FROM discord_allowed WHERE bot=@bot
 UNION ALL
 SELECT user_id,name,added_at,0 AS dm,1 AS instructions FROM discord_instructors WHERE bot=@bot
) GROUP BY user_id ORDER BY min(added_at),user_id
