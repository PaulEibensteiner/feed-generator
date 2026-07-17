
-- NOTE: All definitions using IF NOT EXISTS have to be rerun with OVERWRITE if
-- their definition changes! At some point they will be moved to schema creation.
-- Bound by server/surreal_feed.py: $mydid = "did:<didkey>" record id.
-- Configurable variables (excluding $mydid, see chat for defaults):
-- $max_seed_age    -- how far back to mine seed tags/langs/links/authors
-- $min_recency       -- only consider candidates more recent than (now - this)

-- LET $max_seed_age = "365d";
-- LET $min_recency = "500d";
-- LET $max_candidates = 1000;

-- LET $mydid = "did:plc_3dtmpcr2i7pcm57m7lfxbipj";
-- LET $result_limit = 10;

-- LET $content_based_weight = 0.5
-- LET $collaborative_weight = 0.5
-- LET $following_weight = 0.3
-- LET $inverse_posting_weight = 0.1
-- LET $recency_weight = 0.1
-- LET $popularity_weight = 0.2

-- Minimum-score thresholds: a candidate scoring below ANY of these on the
-- corresponding term is dropped entirely (not just down-weighted). Recency
-- has no separate threshold param -- $min_recency (above) already bounds it,
-- since candidates are pre-filtered to createdAt > now - $min_recency, which
-- guarantees recency_score > 0. Popularity's floor is expressed as a raw
-- like count ($min_likes), not a normalised score, so it can be pushed down
-- into the candidate-selection WHERE clause (via the pre-aggregated
-- awr_like_count_view) instead of computed-then-filtered, for performance.
-- LET $min_content_based_score = 0.0
-- LET $min_collaborative_score = 0.0
-- LET $min_following_score = 0.0
-- LET $min_inverse_posting_score = 0.0
-- LET $min_likes = 0

LET $max_seed_age = <duration>$max_seed_age;
LET $min_recency = <duration>$min_recency;
LET $mydid = <record>$mydid;
LET $content_based_weight = <float>$content_based_weight;
LET $collaborative_weight = <float>$collaborative_weight;
LET $following_weight = <float>$following_weight;
LET $inverse_posting_weight = <float>$inverse_posting_weight;
LET $recency_weight = <float>$recency_weight;
LET $popularity_weight = <float>$popularity_weight;
LET $min_content_based_score = <float>$min_content_based_score;
LET $min_collaborative_score = <float>$min_collaborative_score;
LET $min_following_score = <float>$min_following_score;
LET $min_inverse_posting_score = <float>$min_inverse_posting_score;
LET $min_likes = <int>$min_likes;

-- How to run this surrealdb file from command line while filling variables: 
-- surreal import --namespace $SURREAL_NS --database $SURREAL_DB --username $SURREAL_USER --password $SURREAL_PASS additive-weighted-retrieval.surql
-- cat additive-weighted-retrieval.surql | tr '\n' ' ' | surreal sql --namespace $SURREAL_NS --database $SURREAL_DB --username $SURREAL_USER --password $SURREAL_PASS --hide-welcome

-- BASIS POST COLLECTIONS

-- Private, self-contained views owned by this query file (namespaced `awr_`
-- to avoid clobbering the production `like_count_view` etc. defined in
-- indexer/definitions.rs, which have a different shape (subject_id-keyed)
-- and are relied on by other feeds). The view itself is a SurrealDB "AS SELECT" live view that stays in
-- sync automatically as `posts`/`like` change ("updated on the fly").
DEFINE TABLE IF NOT EXISTS awr_post_count_view TYPE NORMAL AS
  SELECT count() AS postCount, in AS subject FROM posts GROUP BY in;
DEFINE TABLE IF NOT EXISTS awr_like_count_view TYPE NORMAL AS
  SELECT count() AS likeCount, out AS subject FROM like GROUP BY out;

-- Users I follow: forced curators (see COLLABORATIVE FILTERING) and the
-- source of the per-candidate `following_score` below.
LET $followed = (SELECT VALUE out FROM $mydid->follow) ?? [];

-- candidate pool: recent non-reply posts not by me, not already liked by me, capped at
-- $max_candidates
-- NOTE: on SurrealDB 2.x the projection form `SELECT ->like FROM node`
-- silently returns []; graph traversal must live in the FROM clause.
-- See `server/algos/queries/collaborative-filtering.surql` for the same
-- convention. 3.x relaxes this.
LET $candidates = {
    LET $already_liked = (
        SELECT out FROM $mydid->(like WHERE
          createdAt > (time::now() - $min_recency)
          AND meta::tb(out) = 'post'
        )
    ).out;

    LET $already_reposted = (
      SELECT out FROM $mydid->(repost WHERE
        createdAt > (time::now() - $min_recency)
      )
    ).out ?? [];

    -- post_count/like_count are precomputed here (once per candidate) via the
    -- private views above, then reused twice downstream: for the $min_likes
    -- push-down filter just below AND for inverse_posting_score/
    -- popularity_score in the final SELECT, avoiding a second table scan.
    -- NOTE: correlated lookups against an outer SELECT's row require
    -- `$parent.field`, not the bare field name -- otherwise SurrealDB looks
    -- for that field on the *view* table itself and silently returns NONE.
    RETURN SELECT
        id,
        author,
        tags,
        langs,
        links,
        createdAt,
        ((SELECT VALUE postCount FROM awr_post_count_view WHERE subject = $parent.author)[0] ?? 1) AS post_count,
        ((SELECT VALUE likeCount FROM awr_like_count_view WHERE subject = $parent.id)[0] ?? 0) AS like_count
    FROM post
    WHERE root IS NONE
        AND author != $mydid
        AND createdAt > (time::now() - $min_recency)
        AND $already_liked CONTAINSNOT id
        AND $already_reposted CONTAINSNOT id
        -- Performance: push the popularity floor down into candidate
        -- selection via the pre-aggregated view instead of computing
        -- popularity_score for every post and filtering afterwards.
        -- `$min_likes = 0` short-circuits the lookup entirely (the default,
        -- no-filtering case), since a post with zero likes has no row at all
        -- in awr_like_count_view and would otherwise be wrongly excluded.
        AND ($min_likes = 0 OR id IN (SELECT VALUE subject FROM awr_like_count_view WHERE likeCount >= $min_likes))
    LIMIT $max_candidates;
};

-- 1. Collect the user's recent seed posts: liked posts (filtered to post
--    out-nodes), own top-level posts, and reposts, all within $max_seed_age.
--    SurrealDB 2.x requires arrow traversal in the FROM clause, so each
--    engagement type is collected separately. The age filter goes on the
--    *destination* post's createdAt where the edge itself has none (the
--    `posts` edge table), and on the edge `createdAt` for like/repost (the
--    edge records their own timestamp in those tables). `?? []` keeps
--    array::flatten happy when a user has no engagements of a given type.
LET $liked_posts = (
  SELECT id FROM $mydid->(like WHERE
    createdAt > (time::now() - $max_seed_age)
    AND meta::tb(out) = 'post'
  )->post
).id ?? [];

LET $own_posts = (
  SELECT id FROM $mydid->posts->post
  WHERE createdAt > (time::now() - $max_seed_age)
).id ?? [];

LET $reposted_posts = (
  SELECT out FROM $mydid->(repost WHERE
    createdAt > (time::now() - $max_seed_age)
  )
).out ?? [];

-- Flatten the three per-engagement-type arrays (any of which may be missing
-- for a given user) into a single seed post pool.
LET $seed_posts = array::flatten([
  $liked_posts,
  $own_posts,
  $reposted_posts
]);

-- 2. Build distinct seed vocabularies of tags / langs / links from those posts.
--    array::flatten collapses the per-post arrays into one, array::distinct
--    dedupes. Missing fields fall back to [] via the ?? operator.
LET $seed_tags  = array::distinct(array::flatten(
  (SELECT tags  FROM $seed_posts WHERE tags).tags
));
LET $seed_langs = array::distinct(array::flatten(
  (SELECT langs FROM $seed_posts WHERE langs).langs
));
LET $seed_links = array::distinct(array::flatten(
  (SELECT links FROM $seed_posts WHERE links).links
));
LET $seed_authors = array::distinct(
  (SELECT author FROM $seed_posts WHERE author).author
);


-- COLLABORATIVE FILTERING
--
-- Design:
--   1. Find curators: other users who liked at least $curator_min_overlap of
--      the same posts I liked ($liked_posts, computed above).
--   2. curator_score = |overlap with me| / |curator's total post-likes|
--      (within $max_seed_age -- the same recency horizon used for my own
--      seed vocabulary).
--   3. Find other posts these curators liked since $min_recency, excluding
--      posts I already liked myself.
--   4. For each such post, sum the curator_scores of every curator who liked
--      it, then normalise by the maximum raw sum across all posts so the
--      final collaborative_score lands in [0, 1].
--
-- SurrealDB 2.x quirks discovered while building this (verified against a
-- live toy dataset -- see tests/toy_data.surql and tests/test_additive_retrieval.py):
--   * `in IN (SELECT curator FROM $curators)` is WRONG: it compares `in`
--     against an array of OBJECTS `[{curator: ...}]`, which never matches.
--     Use `SELECT VALUE curator FROM $curators` to get a flat array of
--     record ids instead.
--   * `$array CONTAINSNOT scalar` requires both sides to be the SAME type
--     (RecordId vs RecordId, not string vs RecordId). $liked_posts is safe
--     here because it was built via graph traversal (`->post`), so its
--     elements are RecordIds already, matching the `out`/`post` fields
--     compared against it.
--   * `SELECT ... FROM <edge-table> WHERE ... GROUP BY in` silently counts
--     ALL of that did's rows, not just the ones matching WHERE (a known
--     SurrealDB 2.x GROUP BY aggregation bug). Work around it by first
--     projecting the matching rows into a plain array (`SELECT in AS
--     curator, out FROM ...`), then re-aggregating with `array::group()`
--     inside a nested subquery.
--   * Unlike the content-based vocab counts below, the normalisation floor
--     here must guard ONLY against a max of exactly zero (no collaborative
--     signal at all) -- NOT clamp the denominator up to 1, since the max
--     itself is a valid score that can be < 1 (e.g. 0.5). Clamping would
--     silently deflate every collaborative_score.
LET $curator_min_overlap = 2;

-- STEP 1: every OTHER did who liked >= $curator_min_overlap of my liked posts.
LET $matching_likes = SELECT in AS curator, out FROM like
  WHERE out IN $liked_posts AND in != $mydid;

LET $curators_all = SELECT curator, array::len(array::distinct(posts)) AS overlap_count
  FROM (
    SELECT curator, array::group(out) AS posts FROM $matching_likes GROUP BY curator
  );

LET $curators = SELECT * FROM $curators_all WHERE overlap_count >= $curator_min_overlap;

-- STEP 2: curator_score = overlap_count / total post-likes by that curator.
LET $curator_scores_base = SELECT
  curator,
  overlap_count,
  total_likes,
  <float>overlap_count / <float>total_likes AS curator_score
FROM (
  SELECT
    curator,
    overlap_count,
    (SELECT count() FROM like
       WHERE in = $parent.curator
         AND createdAt > (time::now() - $max_seed_age)
         AND meta::tb(out) = 'post'
     GROUP ALL)[0].count AS total_likes
  FROM $curators
);

-- Everyone I follow is ALSO a curator, forced to curator_score = 1.0 (the
-- maximum), regardless of like overlap. If a followed user already
-- qualified via overlap above, the follow-based entry (1.0) wins -- drop
-- their overlap-based row first, then concatenate (`array::flatten` on a
-- 2-element array of arrays acts as concat; SurrealDB 2.x has no
-- `array::concat`). `curator NOT IN $followed` is the plain scalar-in-array
-- membership operator -- NOT the same as the `CONTAINSNOT` pattern used
-- elsewhere in this file, which needs array-on-the-left instead.
LET $followed_curator_scores = (
  SELECT out AS curator, 1.0 AS curator_score FROM $mydid->follow
) ?? [];

LET $curator_scores_base_deduped = SELECT * FROM $curator_scores_base
  WHERE curator NOT IN $followed;

LET $curator_scores = array::flatten([$curator_scores_base_deduped, $followed_curator_scores]);

-- STEP 3: other posts my curators liked since $min_recency, excluding posts
-- I already liked myself.
LET $curator_other_likes = SELECT in AS curator, out AS post FROM like
  WHERE in IN (SELECT VALUE curator FROM $curator_scores)
    AND out IN (SELECT VALUE id FROM $candidates)
    AND createdAt > (time::now() - $min_recency);

-- STEP 4: attach each row's curator_score, sum per post, then normalise.
LET $scored_likes = SELECT
  post,
  (SELECT VALUE curator_score FROM $curator_scores WHERE curator = $parent.curator)[0] AS curator_score
FROM $curator_other_likes;

LET $post_collab_scores = SELECT
  post,
  math::sum(scores) AS raw_collab_score
FROM (
  SELECT post, array::group(curator_score) AS scores FROM $scored_likes GROUP BY post
);

LET $max_collab_score = math::max(
  (SELECT VALUE raw_collab_score FROM $post_collab_scores)
) ?? 0;
LET $collab_denominator = IF $max_collab_score = 0 THEN 1.0 ELSE <float>$max_collab_score END;

LET $collab_scored_posts = SELECT
  post AS id,
  <float>raw_collab_score / $collab_denominator AS collaborative_score
FROM $post_collab_scores;


-- CONTENT BASED FILTERING

-- SurrealDB requires a type annotation for every parameter and an explicit
-- return type on every DEFINE FUNCTION. Parameter types must be any, NOT
-- array/record: SurrealDB validates argument types at CALL time (before the
-- function body runs), so passing NONE (a very common value, since most posts
-- have no tags/langs/links) triggers Expected an array but found NONE and
-- aborts the entire query. The ?? [] operator inside the body turns NONE
-- into [].
--
-- Scores are NORMALISED so the function always returns a float in [0, 1]:
--   tag_term    = |intersect(candidate_tags,  seed_tags)|  / max(|seed_tags|,  1)
--   lang_term   = |intersect(candidate_langs, seed_langs)| / max(|seed_langs|, 1)
--   link_term   = |intersect(candidate_links, seed_links)| / max(|seed_links|, 1)
--   author_term = |intersect([author],        seed_authors)| / max(|seed_authors|, 1)
--   score = (tag_term + lang_term + link_term + author_term) / 4
-- `math::max([n, 1])` guards against div-by-zero when a vocabulary is empty
-- (e.g. the user has no seed tags); without it, SurrealDB returns inf/nan.
-- Integer division floors, so the numerator is cast to <float> explicitly.
DEFINE FUNCTION IF NOT EXISTS fn::content_based_filter(
    $candidate_tags: any,
    $candidate_langs: any,
    $candidate_links: any,
    $candidate_author: any,
    $seed_tags: any,
    $seed_langs: any,
    $seed_links: any,
    $seed_authors: any
) -> float {
    (
        <float>array::len(array::intersect($candidate_tags  ?? [], $seed_tags))  / math::max([array::len($seed_tags ?? []),  1])
        + <float>array::len(array::intersect($candidate_langs ?? [], $seed_langs)) / math::max([array::len($seed_langs ?? []), 1])
        + <float>array::len(array::intersect($candidate_links ?? [], $seed_links)) / math::max([array::len($seed_links ?? []), 1])
        + <float>array::len(array::filter($seed_authors ?? [], |$a| $a = $candidate_author)) / math::max([array::len($seed_authors ?? []), 1])
    ) / 4
};

-- Global popularity normaliser: the maximum like_count among $candidates
-- (already precomputed per-row when the candidate pool was built). Floored
-- at 1 -- a raw count, like the vocabulary sizes above, so clamping the
-- denominator up to 1 when every candidate has 0 likes is correct (0/1 = 0,
-- not a deflated nonzero score).
LET $likes_max = math::max((SELECT VALUE like_count FROM $candidates)) ?? 0;
LET $likes_denominator = math::max([<float>$likes_max, 1.0]);

-- Per-candidate score breakdown, bound to a named variable (rather than an
-- anonymous nested subquery) so each individual score term stays inspectable
-- for debugging/testing. Thresholds are applied afterwards, in the final
-- SELECT, so a candidate scoring below ANY configured minimum is dropped
-- entirely rather than just down-weighted.
LET $scored_candidates = SELECT
  id,
  fn::content_based_filter(tags, langs, links, author, $seed_tags, $seed_langs, $seed_links, $seed_authors) AS content_based_score,
  ((SELECT VALUE collaborative_score FROM $collab_scored_posts WHERE id = $parent.id)[0] ?? 0) AS collaborative_score,
  -- following_score: 1.0 if I follow this candidate's author, else 0.0.
  (IF $followed CONTAINS author THEN 1.0 ELSE 0.0 END) AS following_score,
  -- inverse_posting_score: 1 / (author's top-level post count), sourced
  -- from awr_post_count_view (precomputed on $candidates already, so no
  -- extra lookup needed here). Always in (0, 1] since post_count >= 1
  -- for any author who has authored at least this candidate post.
  (1.0 / <float>post_count) AS inverse_posting_score,
  -- recency_score: linear decay from 1.0 (just posted) to 0.0 (posted
  -- exactly $min_recency ago -- the candidate-selection boundary, so
  -- real candidates always score > 0). Guarded against createdAt
  -- appearing to be in the future (clock skew / same-instant race),
  -- since SurrealDB errors on negative durations rather than clamping.
  (IF createdAt > time::now() THEN 0.0
   ELSE 1.0 - (<float>duration::secs(time::now() - createdAt) / <float>duration::secs($min_recency))
   END) AS recency_score,
  -- popularity_score: post_likes / likes_max, where likes_max is the
  -- maximum like_count among $candidates (computed once below, not
  -- per-row). Always in [0, 1] since like_count <= likes_max by
  -- construction.
  (<float>like_count / $likes_denominator) AS popularity_score,
  createdAt
FROM $candidates;

SELECT
  id,
  content_based_score * $content_based_weight
    + collaborative_score * $collaborative_weight
    + following_score * $following_weight
    + inverse_posting_score * $inverse_posting_weight
    + recency_score * $recency_weight
    + popularity_score * $popularity_weight AS score,
  createdAt
FROM (
  SELECT * FROM $scored_candidates
  WHERE content_based_score >= $min_content_based_score
    AND collaborative_score >= $min_collaborative_score
    AND following_score >= $min_following_score
    AND inverse_posting_score >= $min_inverse_posting_score
)
ORDER BY score DESC, createdAt DESC
LIMIT $result_limit;


