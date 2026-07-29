LET $liked_posts = (
  SELECT ->(like WHERE
    createdAt > (
      time::now() - $max_like_age
    )
    AND meta::tb(out) == 'post') AS likes
  FROM $feeduserdid
).likes.out;
LET $liked_posts2 = (
  SELECT *
  FROM (
    SELECT
      id,
      type::record('like_count_view', [id]).likeCount AS likeCount
    FROM $liked_posts
  )
  WHERE likeCount > 1
  ORDER BY likeCount ASC
  LIMIT 64
).id;

LET $tmp1 = array::flatten(
  (
    SELECT <-like<-did AS curators
    FROM $liked_posts2
  ).curators
);
LET $curators = SELECT
  id,
  score
FROM (
  SELECT
    id,
    count() AS score
  FROM $tmp1
  GROUP BY id
)
WHERE id != $feeduserdid
ORDER BY score DESC
LIMIT 64;

-- This blocklist contains DIDs with more than 10k likes in the last 7 days (for example the Love Fairy), because if a feed user liked a post one of them liked too, they have a significant performance impact and provide no value to the algorithm (because it depends on curation based on matching likes, and users who just like half the posts on the network don't really provide value for this method)
LET $blocklist = [
  did:plc_xxno7p4xtpkxtn4ok6prtlcb,
  did:plc_nykin5up57yvdzicmonul4uk,
  did:plc_z6srowwqbz4srzh4vxqigdp5,
];

LET $curators_filtered = SELECT id,
score
FROM $curators
WHERE $blocklist CONTAINSNOT id;

LET $new_likes = SELECT
  *,
  ->(like WHERE
    createdAt > (
      time::now() - 6h
    )
    AND meta::tb(out) == 'post') AS likes
FROM $curators_filtered;
LET $another_var = SELECT
  id,
  score,
  (
    SELECT
      out,
      createdAt
    FROM $parent.likes
    ORDER BY createdAt DESC
    LIMIT 32
  ).out AS likes
FROM $new_likes;

LET $posts = array::flatten(
  (
    SELECT (
      SELECT
        id,
        $parent.score AS score
      FROM $parent.likes
    ) AS posts
    FROM $another_var
  ).posts
);
LET $liked_posts4 = SELECT id,
math::sum(score) AS totalScore
FROM $posts
GROUP BY id
ORDER BY totalScore DESC
LIMIT 500;
SELECT id 
FROM $liked_posts4 
WHERE $liked_posts 
CONTAINSNOT id;
