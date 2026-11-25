-- Keep the newest frame even when it alone exceeds the byte budget.
DELETE FROM kernel_outbox
WHERE session=@session AND kernel=@kernel AND seq IN (
  SELECT seq FROM (
    SELECT seq,
      SUM(octet_length(frame)) OVER retained AS total,
      COUNT(*) OVER retained AS position
    FROM kernel_outbox
    WHERE session=@session AND kernel=@kernel
    WINDOW retained AS (ORDER BY seq DESC ROWS UNBOUNDED PRECEDING)
  )
  WHERE position > 2048 OR (position > 1 AND total > 67108864)
);
