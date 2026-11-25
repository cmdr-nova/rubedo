DELETE FROM cell_host_media WHERE expires_at <= @now;
