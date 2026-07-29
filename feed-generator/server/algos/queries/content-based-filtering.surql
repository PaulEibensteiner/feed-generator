
-- Bound by server/surreal_feed.py: $mydid = "did:<didkey>" record id.
-- Configurable variables (excluding $mydid, see chat for defaults):
-- $max_seed_age    -- how far back to mine seed tags/langs/links/authors
-- $max_age       -- only consider candidates more recent than (now - this)

LET $max_seed_age = "365d";
LET $max_age = "500d";
LET $max_candidates = 1000;

LET $mydid = "did:plc_3dtmpcr2i7pcm57m7lfxbipj";
LET $result_limit = 10;

LET $max_seed_age = <duration>$max_seed_age;
LET $max_age = <duration>$max_age;
LET $mydid = <record>$mydid;

-- How to run this surrealdb file from command line while filling variables: 
-- surreal import --namespace $SURREAL_NS --database $SURREAL_DB --username $SURREAL_USER --password $SURREAL_PASS additive-weighted-retrieval.surql
-- cat additive-weighted-retrieval.surql | tr '\n' ' ' | surreal sql --namespace $SURREAL_NS --database $SURREAL_DB --username $SURREAL_USER --password $SURREAL_PASS --hide-welcome

-- BASIS POST COLLECTIONS

-- candidate pool: recent non-reply posts not by me, not already liked by me, capped at
-- $max_candidates
-- NOTE: on SurrealDB 2.x the projection form `SELECT ->like FROM node`
-- silently returns []; graph traversal must live in the FROM clause.
-- See `server/algos/queries/collaborative-filtering.surql` for the same
-- convention. 3.x relaxes this.
--
-- WARNING (SurrealDB 3.x): the previous `LET $candidates = { ... RETURN
-- SELECT ... }` block form produced a *streaming* (consumable) result.
-- The first `SELECT ... FROM $candidates` drained it, and every
-- subsequent read silently returned NONE. The block is now flattened to
-- top-level LETs so $candidates is materialised and re-usable.
LET $already_liked = (
    SELECT out FROM $mydid->(like WHERE meta::tb(out) = 'post')
).out;

LET $already_reposted = (
  SELECT out FROM $mydid->(repost WHERE
    createdAt > (time::now() - $max_seed_age)
  )
).out ?? [];

LET $candidates = (
    SELECT
        id,
        author,
        tags,
        langs,
        links,
        createdAt
    FROM post
    WHERE root IS NONE
        AND author != $mydid
        AND createdAt > (time::now() - $max_age)
        AND $already_liked CONTAINSNOT id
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


-- CONTENT BASED FILTERING

-- SurrealDB requires a type annotation for every parameter and an explicit
-- return type on every DEFINE FUNCTION, which is why raw $param, $other, --
-- parsing previously failed with Unexpected token comma, expected colon.
-- Parameter types must be any, NOT array/record: SurrealDB validates
-- argument types at CALL time (before the function body runs), so passing
-- NONE (a very common value, since most posts have no tags/langs/links)
-- triggers Expected an array but found NONE and aborts the entire query.
-- The ?? [] operator inside the body then turns NONE into [].
DEFINE FUNCTION IF NOT EXISTS fn::content_based_filter(
    $candidate_tags: any,
    $candidate_langs: any,
    $candidate_links: any,
    $candidate_author: any,
    $seed_tags: any,
    $seed_langs: any,
    $seed_links: any,
    $seed_authors: any
) -> int {
    array::len(array::intersect($candidate_tags  ?? [], $seed_tags))
    + array::len(array::intersect($candidate_langs ?? [], $seed_langs))
    + array::len(array::intersect($candidate_links ?? [], $seed_links))
    + array::len(array::filter($seed_authors ?? [], |$a| $a = $candidate_author))
};

SELECT 
    id,
    fn::content_based_filter(tags, langs, links, author, $seed_tags, $seed_langs, $seed_links, $seed_authors) AS score,
    createdAt
FROM $candidates
ORDER BY score DESC, createdAt DESC
LIMIT $result_limit;


