SELECT
  `in` AS did,
  count() AS likeCount
FROM like
GROUP BY `in`
ORDER BY likeCount DESC
LIMIT 1;
