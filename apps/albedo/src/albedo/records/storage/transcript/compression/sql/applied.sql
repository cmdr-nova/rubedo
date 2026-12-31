SELECT EXISTS(SELECT 1 FROM migrations WHERE name='transcript_sharing') AS transcripts,
       EXISTS(SELECT 1 FROM migrations WHERE name='cell_packing') AS cells,
       EXISTS(SELECT 1 FROM transcript) OR EXISTS(SELECT 1 FROM cells) AS written;
