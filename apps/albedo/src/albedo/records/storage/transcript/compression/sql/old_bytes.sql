-- albedo: columns bytes:INTEGER
-- Lengths come from the record headers, so no large row is read.
SELECT (SELECT COALESCE(SUM(length(payload)),0) FROM transcript
        WHERE payload_id IS NULL AND raw_bytes IS NULL AND length(payload)>=64)
     + (SELECT COALESCE(SUM(octet_length(source)),0) FROM cells
        WHERE source_frame IS NULL AND octet_length(source)>=512) AS bytes;
