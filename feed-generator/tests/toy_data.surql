-- Toy database fixture for the additive-weighted-retrieval algorithm tests.
--
-- Layout (alice is the feed user / $mydid):
--   4 users: alice (en), bob (en), carol (es), dave (es), eve (en)
--   eve is a collaborative-test curator: she shares 2 of alice's liked posts
--   and also likes a candidate post (p2_plc_alice) so collaborative_score > 0.
--   3 posts each: p1=#crypto, p2=#art, p3=#poetry+#furry
--   12 top-level posts total
--   12 likes (3 per user) + 3 likes from eve
--   4 reposts (1 per user)
--   4 link posts (alice/p1, bob/p2, carol/p2, dave/p3) -> https://bsky.social/about
--
-- Expected post-algorithm counts (verified by test_additive_weighted_retrieval.py):
--   candidates        = 5   (12 - 3 own by alice - 3 already liked - 1 already reposted)
--   seed_posts        = 7   (3 liked + 3 own + 1 reposted, no overlaps)
--   seed_tags         = 4   (#crypto #art #poetry #furry)
--   seed_langs        = 2   (en, es)
--   seed_links        = 1   (bsky.social/about)
--   seed_authors      = 4   (alice, bob, carol, dave)
--   sum tag_intersections across candidates  = 7
--   sum lang_intersections across candidates = 5
--   sum link_intersections across candidates = 3  (>1)
--   sum author_intersections across candidates = 5 (>1)
--
-- Collaborative-filtering design (step added for the evaluator test):
--   alice likes:   p1_bob, p3_carol, p2_dave   (her $liked_posts)
--   eve   likes:   p3_carol, p2_dave           (2 shared => qualified curator)
--                + p2_bob                      (a candidate => collaborative_score)
--                + p1_alice                    (extra like => total count 4, score 0.5)
--   So collaborative_score(p2_bob) = 0.5 (only eve) / max_collab_score = 1.0
--
-- Followed-curator design (alice follows carol):
--   alice follows carol -> carol is a forced curator with curator_score = 1.0,
--   regardless of her like overlap (which is 0 -- she shares none of alice's
--   liked posts). carol's other likes (excluding alice's own liked_posts) are
--   p2_alice (not a candidate), p3_bob, p1_dave (both candidates) -> she
--   contributes 1.0 to each. This also gives p2_carol a following_score of 1
--   (carol is a candidate author alice follows); all other candidates get 0.
--
-- Popularity differentiation: dave additionally likes p2_carol (a candidate
-- not otherwise entangled with any curator), giving it 2 likes vs 1 for every
-- other candidate -- likes_max among candidates = 2.

-- 1) Schema (SCHEMALESS keeps the fixture terse; the algorithm only relies on
--    fields/edges named below).
REMOVE TABLE IF EXISTS like;
REMOVE TABLE IF EXISTS repost;
REMOVE TABLE IF EXISTS posts;
REMOVE TABLE IF EXISTS replies;
REMOVE TABLE IF EXISTS replyto;
REMOVE TABLE IF EXISTS post;
REMOVE TABLE IF EXISTS did;
REMOVE TABLE IF EXISTS follow;

DEFINE TABLE did SCHEMALESS;
DEFINE TABLE post SCHEMALESS;
-- Cached top-level flag for sargable candidate-pool filter
-- (`is_top_level = true` instead of `root IS NONE`).
DEFINE FIELD is_top_level ON TABLE post VALUE (root IS NONE) TYPE bool;
DEFINE TABLE posts   TYPE RELATION FROM did  TO post;
DEFINE TABLE replies TYPE RELATION FROM did  TO post;
DEFINE TABLE replyto TYPE RELATION FROM post TO post;
DEFINE TABLE like    TYPE RELATION FROM did  TO post;
-- Cached target-table name so seed/co-liker scans can filter on
-- `target_type = 'post'` instead of the non-sargable `meta::tb(out) = 'post'`.
DEFINE FIELD target_type ON TABLE like VALUE meta::tb(out) TYPE string;
DEFINE TABLE repost  TYPE RELATION FROM did  TO post;
DEFINE TABLE follow  TYPE RELATION FROM did  TO did;

-- additive-weighted-retrieval.surql no longer self-defines these -- they
-- now live in indexer/src/database/definitions.rs (applied automatically
-- on every indexer startup), so this fixture recreates them here too, same
-- as it already does for is_top_level/target_type above.
DEFINE TABLE awr_post_count_view TYPE NORMAL AS
  SELECT count() AS postCount, in AS subject FROM posts GROUP BY in;
DEFINE TABLE awr_like_count_view TYPE NORMAL AS
  SELECT count() AS likeCount, out AS subject FROM like GROUP BY out;
DEFINE FUNCTION fn::awr_content_based_filter(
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

-- 2) Five actors --------------------------------------------------------
CREATE did:plc_alice SET handle = "alice.test", createdAt = d"2026-01-01T00:00:00Z";
CREATE did:plc_bob   SET handle = "bob.test",   createdAt = d"2026-01-01T00:00:00Z";
CREATE did:plc_carol SET handle = "carol.test", createdAt = d"2026-01-01T00:00:00Z";
CREATE did:plc_dave  SET handle = "dave.test",  createdAt = d"2026-01-01T00:00:00Z";
CREATE did:plc_eve   SET handle = "eve.test",   createdAt = d"2026-01-01T00:00:00Z";

-- 3) Twelve top-level posts. `root` is unset -> `root IS NONE` keeps them as
--    candidates. Per-user pattern: p1=#crypto, p2=#art, p3=#poetry+#furry.
CREATE post:p1_plc_alice SET author = did:plc_alice, text = "alice crypto",
  tags = ["#crypto"], langs = ["en"], links = ["https://bsky.social/about"],
  createdAt = d"2026-07-10T10:00:00Z";
CREATE post:p2_plc_alice SET author = did:plc_alice, text = "alice art",
  tags = ["#art"], langs = ["en"], createdAt = d"2026-07-10T11:00:00Z";
CREATE post:p3_plc_alice SET author = did:plc_alice, text = "alice poetry furry",
  tags = ["#poetry", "#furry"], langs = ["en"], createdAt = d"2026-07-10T12:00:00Z";

CREATE post:p1_plc_bob SET author = did:plc_bob, text = "bob crypto",
  tags = ["#crypto"], langs = ["en"], createdAt = d"2026-07-10T13:00:00Z";
CREATE post:p2_plc_bob SET author = did:plc_bob, text = "bob art",
  tags = ["#art"], langs = ["en"], links = ["https://bsky.social/about"],
  createdAt = d"2026-07-10T14:00:00Z";
CREATE post:p3_plc_bob SET author = did:plc_bob, text = "bob poetry furry",
  tags = ["#poetry", "#furry"], langs = ["en"], createdAt = d"2026-07-10T15:00:00Z";

CREATE post:p1_plc_carol SET author = did:plc_carol, text = "carol crypto",
  tags = ["#crypto"], langs = ["es"], createdAt = d"2026-07-10T16:00:00Z";
CREATE post:p2_plc_carol SET author = did:plc_carol, text = "carol art",
  tags = ["#art"], langs = ["es"], links = ["https://bsky.social/about"],
  createdAt = d"2026-07-10T17:00:00Z";
CREATE post:p3_plc_carol SET author = did:plc_carol, text = "carol poetry furry",
  tags = ["#poetry", "#furry"], langs = ["es"], createdAt = d"2026-07-10T18:00:00Z";

CREATE post:p1_plc_dave SET author = did:plc_dave, text = "dave crypto",
  tags = ["#crypto"], langs = ["es"], createdAt = d"2026-07-10T19:00:00Z";
CREATE post:p2_plc_dave SET author = did:plc_dave, text = "dave art",
  tags = ["#art"], langs = ["es"], createdAt = d"2026-07-10T20:00:00Z";
CREATE post:p3_plc_dave SET author = did:plc_dave, text = "dave poetry furry",
  tags = ["#poetry", "#furry"], langs = ["es"], links = ["https://bsky.social/about"],
  createdAt = d"2026-07-10T21:00:00Z";

-- 4) Author -> top-level post edges (the algorithm follows `->posts->post`).
RELATE did:plc_alice->posts->post:p1_plc_alice SET id = "p1_plc_alice";
RELATE did:plc_alice->posts->post:p2_plc_alice SET id = "p2_plc_alice";
RELATE did:plc_alice->posts->post:p3_plc_alice SET id = "p3_plc_alice";
RELATE did:plc_bob->posts->post:p1_plc_bob     SET id = "p1_plc_bob";
RELATE did:plc_bob->posts->post:p2_plc_bob     SET id = "p2_plc_bob";
RELATE did:plc_bob->posts->post:p3_plc_bob     SET id = "p3_plc_bob";
RELATE did:plc_carol->posts->post:p1_plc_carol SET id = "p1_plc_carol";
RELATE did:plc_carol->posts->post:p2_plc_carol SET id = "p2_plc_carol";
RELATE did:plc_carol->posts->post:p3_plc_carol SET id = "p3_plc_carol";
RELATE did:plc_dave->posts->post:p1_plc_dave   SET id = "p1_plc_dave";
RELATE did:plc_dave->posts->post:p2_plc_dave   SET id = "p2_plc_dave";
RELATE did:plc_dave->posts->post:p3_plc_dave   SET id = "p3_plc_dave";

-- 5) Likes. alice's likes determine both her seed set and candidate exclusions.
--    She likes one post by each of bob, carol, dave so that every actor ends up
--    represented in seed_authors.
RELATE did:plc_alice->like->post:p1_plc_bob   SET id = "lk_a_b1_plc_alice", createdAt = d"2026-07-11T10:00:00Z";
RELATE did:plc_alice->like->post:p3_plc_carol SET id = "lk_a_c3_plc_alice", createdAt = d"2026-07-11T11:00:00Z";
RELATE did:plc_alice->like->post:p2_plc_dave  SET id = "lk_a_d2_plc_alice", createdAt = d"2026-07-11T12:00:00Z";

RELATE did:plc_bob->like->post:p1_plc_alice   SET id = "lk_b_a1_plc_bob",   createdAt = d"2026-07-12T10:00:00Z";
RELATE did:plc_bob->like->post:p2_plc_carol   SET id = "lk_b_c2_plc_bob",   createdAt = d"2026-07-12T11:00:00Z";
RELATE did:plc_bob->like->post:p3_plc_dave    SET id = "lk_b_d3_plc_bob",   createdAt = d"2026-07-12T12:00:00Z";

RELATE did:plc_carol->like->post:p2_plc_alice SET id = "lk_c_a2_plc_carol", createdAt = d"2026-07-12T10:30:00Z";
RELATE did:plc_carol->like->post:p3_plc_bob   SET id = "lk_c_b3_plc_carol", createdAt = d"2026-07-12T11:30:00Z";
RELATE did:plc_carol->like->post:p1_plc_dave  SET id = "lk_c_d1_plc_carol", createdAt = d"2026-07-12T12:30:00Z";

RELATE did:plc_dave->like->post:p3_plc_alice  SET id = "lk_d_a3_plc_dave",  createdAt = d"2026-07-12T10:15:00Z";
RELATE did:plc_dave->like->post:p1_plc_bob    SET id = "lk_d_b1_plc_dave",  createdAt = d"2026-07-12T11:15:00Z";
RELATE did:plc_dave->like->post:p1_plc_carol  SET id = "lk_d_c1_plc_dave",  createdAt = d"2026-07-12T12:15:00Z";

-- eve shares 2 of alice's likes (p3_carol, p2_dave) -> qualifies as a curator
-- (>= 2 overlaps). eve has 4 likes total -> curator_score = 2/4 = 0.5.
-- eve also likes p2_bob (a candidate) and p1_alice (counted in her total).
RELATE did:plc_eve->like->post:p3_plc_carol SET id = "lk_e_c3_plc_eve", createdAt = d"2026-07-13T09:00:00Z";
RELATE did:plc_eve->like->post:p2_plc_dave  SET id = "lk_e_d2_plc_eve", createdAt = d"2026-07-13T09:30:00Z";
RELATE did:plc_eve->like->post:p2_plc_bob   SET id = "lk_e_b2_plc_eve", createdAt = d"2026-07-13T10:00:00Z";
RELATE did:plc_eve->like->post:p1_plc_alice SET id = "lk_e_a1_plc_eve", createdAt = d"2026-07-13T10:30:00Z";

-- Extra like to differentiate popularity score among candidates (see header).
-- dave does not otherwise become a curator (his overlap with alice stays at 1,
-- via p1_bob, below curator_min_overlap=2), so this has no collaborative-
-- filtering side effects.
RELATE did:plc_dave->like->post:p2_plc_carol SET id = "lk_d_c2_plc_dave", createdAt = d"2026-07-13T09:45:00Z";

-- alice follows carol: makes carol a forced curator (score 1.0) and gives
-- candidates authored by carol a following_score of 1.
RELATE did:plc_alice->follow->did:plc_carol SET id = "fw_a_c_plc_alice", createdAt = d"2026-07-11T09:00:00Z";

-- 6) Reposts. alice reposts carol/p1 (not in her liked posts, not authored by
--    her), which makes seed_posts = 3 + 3 + 1 = 7 (no overlap).
RELATE did:plc_alice->repost->post:p1_plc_carol SET id = "rp_a_c1_plc_alice", createdAt = d"2026-07-13T10:00:00Z";
RELATE did:plc_bob->repost->post:p2_plc_dave    SET id = "rp_b_d2_plc_bob",   createdAt = d"2026-07-13T11:00:00Z";
RELATE did:plc_carol->repost->post:p3_plc_alice SET id = "rp_c_a3_plc_carol", createdAt = d"2026-07-13T12:00:00Z";
RELATE did:plc_dave->repost->post:p2_plc_bob    SET id = "rp_d_b2_plc_dave",  createdAt = d"2026-07-13T13:00:00Z";

-- Sanity cross-checks cross-cutting the modelling; run manually if you suspect
-- a regression in toy data alone.
--
SELECT count() as post_count FROM post GROUP ALL;                 -- 12
SELECT count() as did_count FROM did GROUP ALL;                  -- 5
SELECT count() FROM like GROUP ALL;                 -- 17
SELECT count() FROM repost GROUP ALL;               -- 4
SELECT count() FROM follow GROUP ALL;               -- 1
SELECT count() FROM did:plc_alice->posts GROUP ALL;           -- 3
SELECT count() FROM did:plc_alice->like GROUP ALL;            -- 3
SELECT count() FROM did:plc_alice->repost GROUP ALL;          -- 1
