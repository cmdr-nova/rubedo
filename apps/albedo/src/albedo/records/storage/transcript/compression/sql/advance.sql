-- Only the worker that read from this position may move it on.
UPDATE history_compression_passes SET position=@to, finished=@finished
WHERE name=@name AND position=@from AND finished=0
RETURNING position;
