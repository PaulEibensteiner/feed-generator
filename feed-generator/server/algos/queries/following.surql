-- Posts and reposts from ppl you are following
LET $following = (
  SELECT ->follow.out AS following
  FROM $feeduserdid
).following;

LET $reposts = SELECT
  id AS repost,
  out AS id,
  createdAt
FROM array::flatten(
  array::flatten(
    (
      SELECT (
        SELECT ->(repost WHERE createdAt > (
          time::now() - 24h
        )) AS reposts
        FROM $parent.id
      ) AS reposts
      FROM $following
    ).reposts.reposts
  )
);
LET $posts = SELECT
  id,
  createdAt
FROM array::flatten(
  array::flatten(
    (
      SELECT (
        SELECT ->(posts WHERE createdAt > (
          time::now() - 24h
        )).out AS posts
        FROM $parent.id
      ) AS posts
      FROM $following
    ).posts.posts
  )
);

SELECT * FROM array::concat($reposts, $posts) ORDER BY createdAt DESC LIMIT 1000;
