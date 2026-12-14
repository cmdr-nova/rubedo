INSERT INTO proxy_responses(
  id, previous, profile, system, fingerprint, thread, input, output, last_used
) VALUES(
  @id, @previous, @profile, @system, @fingerprint, @thread, @input, @output, @now
)
