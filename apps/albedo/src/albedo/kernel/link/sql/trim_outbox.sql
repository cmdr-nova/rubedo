-- Keep the newest frame even when it alone exceeds the byte budget.
DELETE FROM kernel_outbox
WHERE session=@session AND kernel=@kernel AND seq IN (
  SELECT seq FROM (
    SELECT seq,
      SUM(octet_length(frame)) OVER (ORDER BY seq DESC) AS total,
      ROW_NUMBER() OVER (ORDER BY seq DESC) AS position
    FROM kernel_outbox
    WHERE session=@session AND kernel=@kernel
  )
  WHERE position > 2048 OR (position > 1 AND total > 67108864)
);
