-- returns: ReservationRow
INSERT INTO antigravity_request_state(session,trajectory,next_request) VALUES(@session,@trajectory,1) ON CONFLICT(session) DO UPDATE SET next_request=next_request+1 WHERE typeof(next_request)='integer' AND next_request>0 AND next_request<9223372036854775807 RETURNING trajectory,CAST(next_request-1 AS INTEGER) AS "index!"
