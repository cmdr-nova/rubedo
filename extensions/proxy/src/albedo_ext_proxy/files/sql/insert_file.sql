-- albedo: binds bytes:INTEGER, width:INTEGER, height:INTEGER, now:INTEGER
INSERT INTO proxy_files(
  id, profile, filename, mime_type, bytes, width, height, created, last_used
) VALUES(
  @id, @profile, @filename, @mime_type, @bytes, @width, @height, @now, @now
)
