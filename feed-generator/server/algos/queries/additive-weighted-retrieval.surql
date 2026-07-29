
-- NOTE: All definitions using IF NOT EXISTS have to be rerun with OVERWRITE if
-- their definition changes! At some point they will be moved to schema creation.
-- Bound by server/surreal_feed.py: $mydid = "did:<didkey>" record id.
-- Configurable variables (excluding $mydid, see chat for defaults):
-- $max_seed_age    -- how far back to mine seed tags/langs/links/authors
-- $max_age       -- only consider candidates more recent than (now - this)

-- LET $max_seed_age = "365d";
-- LET $max_age = "500d";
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
-- has no separate threshold param -- $max_age (above) already bounds it,
-- since candidates are pre-filtered to createdAt > now - $max_age, which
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
LET $max_age = <duration>$max_age;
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

-- Internal tuning constants (not caller-bound parameters). Collected here
-- so every knob in the algorithm is visible/adjustable from one place.
LET $curator_min_overlap   = 2;    -- min post-overlap with me to qualify as a curator
LET $curator_topk          = 64;   -- final curator-list size cap
LET $curator_overfetch     = 128;  -- over-fetch size (by overlap) before paying for the recent_likes lookup below
LET $curator_max_recent    = 1000; -- drop mega-likers (poor discriminative signal, expensive to keep scoring)
LET $curator_recent_window = $max_seed_age; -- same horizon as seed mining, used for curator overlap + recency
LET $collab_seed_limit     = 128;  -- bounds the co-liker fan-out below regardless of how many posts were liked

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

-- NOTE: no index needed on `subject` here. All per-row lookups below use
-- `type::record('view', [key]).field` -- a direct record-id KV point get,
-- not a `WHERE subject = ...` field scan -- so there is nothing for a
-- `subject` index to accelerate. (An index WAS added here at one point to
-- try to fix a `WHERE subject = $parent.X` correlated-lookup stall, but
-- that correlated form never used it anyway -- see the type::record note
-- below -- so the index was dead weight and has been removed.)

-- Users I follow: forced curators (see COLLABORATIVE FILTERING) and the
-- source of the per-candidate `following_score` below.
LET $followed = (SELECT VALUE out FROM $mydid->follow) ?? [];


-- candidate pool: recent non-reply posts not by me, not already liked by me, capped at
-- $max_candidates
--
-- WARNING (SurrealDB 3.x): the previous `LET $candidates = { ... RETURN
-- SELECT ... }` block form produced a *streaming* (consumable) result.
-- The first `SELECT ... FROM $candidates` drained it, and every
-- subsequent read silently returned NONE, breaking all downstream stages
-- ($curator_other_likes, $scored_candidates, the final SELECT). The block
-- is now flattened: $already_liked / $already_reposted are hoisted to
-- top-level LETs and $candidates is assigned the SELECT result *directly*
-- (parenthesised subquery), which materialises the array and is safe to
-- read any number of times.
--
-- $popular_post_ids is hoisted here (rather than inlined as
-- `id IN (SELECT VALUE subject FROM ...)` in the candidate WHERE below)
-- for the same planner reason documented there: a literal / LET-bound
-- array operand keeps the predicate sargable (pre_decode_filter: yes).
--
-- NB (eager LET evaluation): SurrealDB evaluates top-level LETs even when
-- the value is never referenced downstream. Unconditionally materialising
-- $popular_post_ids would scan the full 177k-row awr_like_count_view on
-- EVERY query even in the common $min_likes = 0 case (the array is then
-- never tested, since the candidate WHERE is `$min_likes = 0 OR id IN ...`,
-- and the OR short-circuits). Appending `AND $min_likes > 0` to the WHERE
-- collapses the SELECT to a no-op (<100µs) on the default path: when
-- $min_likes = 0 the WHERE is statically false, so no view rows are
-- emitted and no scan runs -- but the variable still resolves to an
-- array (empty), so the downstream `id IN $popular_post_ids` predicate
-- keeps its sargable `[...]` shape rather than degrading back to
-- `INSIDE (ProjectValue)`. When $min_likes > 0 the extra conjunct is
-- always true and the real `likeCount >= $min_likes` filter applies.
LET $popular_post_ids = SELECT VALUE subject FROM awr_like_count_view
  WHERE likeCount >= $min_likes AND $min_likes > 0;

LET $already_liked = (
    SELECT out FROM $mydid->(like WHERE
      createdAt > (time::now() - $max_age)
      AND target_type = 'post'
    )
).out;

LET $already_reposted = (
  SELECT out FROM $mydid->(repost WHERE
    createdAt > (time::now() - $max_age)
  )
).out ?? [];

-- post_count/like_count are precomputed here (once per candidate) via the
-- private views above, then reused twice downstream: for the $min_likes
-- push-down filter just below AND for inverse_posting_score/
-- popularity_score in the final SELECT, avoiding a second table scan.
--
-- PERF: lookups against the aggregate views MUST be record-id point gets
-- via `type::record('view', [key]).field`, NOT `WHERE subject = $parent.X`.
-- The correlated-WHERE form is invisible to the planner (the bind value
-- only exists per outer row, so the index cannot be used) and degrades to
-- a full TableScan of the view ONCE PER OUTER ROW. The point get is a
-- direct KV fetch that does not even appear in EXPLAIN. The view's
-- auto-derived primary key packs the GROUP BY key in an array
-- (`awr_like_count_view:[<subject>]`), hence the array form `[id]`/`[author]`.
LET $candidates = (
    SELECT
        id,
        author,
        tags,
        langs,
        links,
        createdAt,
        (type::record('awr_post_count_view', [$parent.author]).postCount ?? 1) AS post_count,
        (type::record('awr_like_count_view', [$parent.id]).likeCount ?? 0) AS like_count
    FROM post
    WHERE is_top_level = true
        AND author != $mydid
        AND createdAt > (time::now() - $max_age)
        AND $already_liked CONTAINSNOT id
        AND $already_reposted CONTAINSNOT id
        -- Performance: push the popularity floor down into candidate
        -- selection via the pre-aggregated view instead of computing
        -- popularity_score for every post and filtering afterwards.
        -- `$min_likes = 0` short-circuits the lookup entirely (the default,
        -- no-filtering case): $popular_post_ids resolves to [] (see the
        -- `AND $min_likes > 0` guard in its LET above), and the
        -- `$min_likes = 0 OR ...` predicate is true by the first disjunct,
        -- so the membership arm is never evaluated. A post with zero likes
        -- has no row at all in awr_like_count_view and would otherwise be
        -- wrongly excluded.
        --
        -- NB (3.x planner quirk): the IN-list operand MUST be a literal /
        -- LET-bound array, NOT an inline `SELECT VALUE ...` subquery. An
        -- inline subquery makes the predicate `id INSIDE (ProjectValue)`,
        -- which the planner marks non-sargable -- forcing a full decode
        -- of every `post` row before the membership test can run.
        -- Hoisting to a top-level LET materialises the array once, so the
        -- predicate becomes `id INSIDE [<rid>, ...]` and is applied
        -- pre-decode (one indexed scan, not a per-row correlated subquery).
        AND ($min_likes = 0 OR id IN $popular_post_ids)
    LIMIT $max_candidates
);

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
    AND target_type = 'post'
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

-- STEP A (optimization-plan.md): bounded, niche-first collaborative-
-- filtering seed. Ordering by ascending like-count surfaces posts liked by
-- few people first -- the ones most likely to identify a genuine niche
-- overlap -- and $collab_seed_limit (see constants at top of file) bounds
-- the co-liker fan-out below regardless of how many posts the user has
-- liked (an active user may have liked thousands within $max_seed_age).
LET $collab_seed = (
  SELECT id, lc FROM (
    SELECT id,
      (type::record('awr_like_count_view', [$parent.id]).likeCount ?? 0) AS lc
    FROM post
    WHERE id IN $liked_posts
  )
  ORDER BY lc ASC
  LIMIT $collab_seed_limit
).id;


-- COLLABORATIVE FILTERING
--
-- Design:
--   1. Find curators: other users who liked at least $curator_min_overlap of
--      the same posts I liked ($liked_posts, computed above).
--   2. curator_score = |overlap with me| / |curator's total post-likes|
--      (within $max_seed_age -- the same recency horizon used for my own
--      seed vocabulary).
--   3. Find other posts these curators liked since $max_age, excluding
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

-- STEP B (optimization-plan.md): bounded co-liker scan against the niche
-- $collab_seed (<= $collab_seed_limit posts, see STEP A above) instead of
-- the full, unbounded $liked_posts, restricted to $curator_recent_window so
-- overlap only comes from recent likes (matches the windowed divisor
-- computed below in $curator_recent_likes). `out IN $collab_seed AND
-- target_type = 'post'` matches the composite index
-- idx_like_out_target(out, target_type) (target_type is redundant for
-- correctness -- every id in $collab_seed is already a post -- but keeps
-- the predicate shaped like the index).
LET $recent_matching_likes = SELECT in AS curator, out FROM like
  WHERE out IN $collab_seed AND target_type = 'post' AND in != $mydid 
    AND createdAt > (time::now() - $curator_recent_window);

LET $co_likers_all = SELECT curator, array::len(array::distinct(posts)) AS overlap_count
  FROM (
    SELECT curator, array::group(out) AS posts FROM $recent_matching_likes GROUP BY curator
  );

-- Over-fetch by overlap (bounded at $curator_overfetch).
LET $curator_overfetch_pool = SELECT * FROM $co_likers_all
  WHERE overlap_count >= $curator_min_overlap
  ORDER BY overlap_count DESC
  LIMIT $curator_overfetch;

-- Batched recent_likes: ONE grouped index scan across all overfetched
-- curators (UnionIndexScan via IN, same pattern as $recent_matching_likes
-- above) instead of $curator_overfetch separate correlated subqueries --
-- each of which was its own round-trip against the `like` table. Curators
-- with zero qualifying recent likes simply have no row here (handled via
-- `?? 0` in the join below).
--
-- The IN-list must be a LET-bound array, not an inline `SELECT VALUE ...`
-- subquery: SurrealDB's 3.x planner treats an inline subquery operand as
-- opaque (`INSIDE (ProjectValue)`), which disables pre-decode filtering
-- and forces a full table scan. A materialised array keeps the predicate
-- sargable.
LET $curator_overfetch_ids = SELECT VALUE curator FROM $curator_overfetch_pool;

LET $curator_recent_likes = SELECT in AS curator, count() AS recent_likes FROM like
  WHERE in IN $curator_overfetch_ids
    AND createdAt > (time::now() - $curator_recent_window)
    AND target_type = 'post'
  GROUP BY curator;

-- Join back onto the overfetch pool. This correlated lookup is now against
-- a small in-memory array (<=$curator_overfetch rows), not a table scan.
LET $curator_pool = SELECT
  curator,
  overlap_count,
  ((SELECT VALUE recent_likes FROM $curator_recent_likes WHERE curator = $parent.curator)[0] ?? 0) AS recent_likes
FROM $curator_overfetch_pool;

-- Final cut: drop mega-likers (poor signal) and curators with zero
-- qualifying recent likes. `recent_likes > 0` is required because
-- curator_score below divides by recent_likes -- without this guard, a
-- curator whose only overlap came from likes outside
-- $curator_recent_window could reach here with recent_likes = 0 and
-- produce an infinite/NaN curator_score. Cap at $curator_topk by overlap;
-- may return fewer than $curator_topk curators -- acceptable.
LET $curators = SELECT curator, overlap_count, recent_likes FROM $curator_pool
  WHERE recent_likes <= $curator_max_recent AND recent_likes > 0
  ORDER BY overlap_count DESC
  LIMIT $curator_topk;

-- curator_score = overlap_count / recent_likes (live, bounded-window count
-- computed above -- no separate total_likes lookup needed).
LET $curator_scores_base = SELECT
  curator,
  overlap_count,
  recent_likes,
  <float>overlap_count / <float>recent_likes AS curator_score
FROM $curators;

-- Everyone I follow is ALSO a curator, forced to curator_score = 1.0 (the
-- maximum), regardless of like overlap. If a followed user already
-- qualified via overlap above, the follow-based entry (1.0) wins -- drop
-- their overlap-based row first, then concatenate (`array::flatten` on a
-- 2-element array of arrays acts as concat; SurrealDB 2.x has no
-- `array::concat`). `curator NOT IN $followed` is the plain scalar-in-array
-- membership operator -- NOT the same as the `CONTAINSNOT` pattern used
-- elsewhere in this file, which needs array-on-the-left instead.
--
-- SUSPECTED BUG: $followed_curator_scores is built directly from
-- $mydid->follow with no dedup. If the follow graph ever contains more
-- than one edge to the same target did (a data-integrity anomaly not
-- expected under normal indexer operation, but not schema-enforced
-- either), this array would carry duplicate rows for that curator.
-- Currently this would NOT double-count their collaborative_score
-- contribution (downstream lookups in $scored_likes take `[0]` of the
-- matching rows in $curator_scores, they don't sum over duplicates) --
-- but it is unguarded. If duplicate follow edges are ever possible, dedup
-- with `array::distinct` before the flatten below.
LET $followed_curator_scores = (
  SELECT out AS curator, 1.0 AS curator_score FROM $mydid->follow
) ?? [];

LET $curator_scores_base_deduped = SELECT * FROM $curator_scores_base
  WHERE curator NOT IN $followed;

LET $curator_scores = array::flatten([$curator_scores_base_deduped, $followed_curator_scores]);

-- STEP 3: other posts my curators liked since $max_age, excluding posts
-- I already liked myself.
--
-- Both IN-lists ($curator_ids, $candidate_ids) MUST be LET-bound arrays,
-- not inline `SELECT VALUE ...` subqueries: an inline subquery operand
-- shapes the predicate as `in INSIDE (ProjectValue) AND out INSIDE
-- (ProjectValue) ...`, which the 3.x planner marks non-sargable, forcing
-- a full decode of EVERY `like` row before the membership tests can
-- short-circuit. Materialising the arrays keeps the predicate sargable.
LET $curator_ids = SELECT VALUE curator FROM $curator_scores;
LET $candidate_ids = SELECT VALUE id FROM $candidates;

LET $curator_other_likes = SELECT in AS curator, out AS post FROM like
  WHERE in IN $curator_ids
    AND out IN $candidate_ids
    AND createdAt > (time::now() - $max_age);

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
  -- exactly $max_age ago -- the candidate-selection boundary, so
  -- real candidates always score > 0). Guarded against createdAt
  -- appearing to be in the future (clock skew / same-instant race),
  -- since SurrealDB errors on negative durations rather than clamping.
  (IF createdAt > time::now() THEN 0.0
   ELSE 1.0 - (<float>duration::secs(time::now() - createdAt) / <float>duration::secs($max_age))
   END) AS recency_score,
  -- popularity_score: post_likes / likes_max, where likes_max is the
  -- maximum like_count among $candidates (computed once below, not
  -- per-row). Always in [0, 1] since like_count <= likes_max by
  -- construction.
  (<float>like_count / $likes_denominator) AS popularity_score,
  createdAt
FROM $candidates;

(SELECT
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
LIMIT $result_limit).id;


