SELECT payload FROM cell_host_media
WHERE receipt = @receipt AND session = @session AND cell = @cell AND expires_at > @now;
