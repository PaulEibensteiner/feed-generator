# Additive Weighted Retrieval — Optimization Plan

## Overview

The goal is to bound every fan-out stage by an explicit LIMIT (skyfeed-style) so the per-request query scales to Bluesky volume without precomputation, plus targeted index/computed-field work to make those bounded stages cheap. The output `id[]` list is cached TTL=1 min in Python.

## Architectural principle

> No precomputation, no event-maintained caches. All bounds come from LIMITs at every fan-out stage, reinforced by indexes and computed fields. Staleness is handled by a short cache TTL.

---

## 1. Schema additions (one-time, add to definitions.rs)

### 1a. Computed field + composite index on `like`

Replaces the non-sargable `meta::tb(out) = 'post'` (issue #7) and adds a composite index for the curator recent-likes lookup.

```surql
-- Store the target table name once at write time (issue #7).
DEFINE FIELD target_type ON TABLE like
    VALUE meta::tb(out)
    TYPE string;

-- Composite index: enables `WHERE out = $post AND target_type = 'post'`
-- on co-liker scans (STEP 1 below).
DEFINE INDEX idx_like_out_target ON TABLE like FIELDS out, target_type;

-- Composite index: enables `WHERE in = $curator AND createdAt > ...`
-- (the `recent_likes` count for the curator filter).
DEFINE INDEX idx_like_in_created ON TABLE like FIELDS in, createdAt;
```

### 1b. Composite index on `post` for candidate-pool selection (issue #6)

`WHERE root IS NONE AND createdAt > ...` — verify with `EXPLAIN` whether `root IS NONE` is sargable. If not (likely), add a boolean leading field:

```surql
DEFINE FIELD is_top_level ON TABLE post
    VALUE (root IS NONE)
    TYPE bool;

DEFINE INDEX idx_post_toplevel_created
    ON TABLE post FIELDS is_top_level, createdAt;
```

Then rewrite the candidate-pool `WHERE` as:
```surql
WHERE is_top_level = true
  AND author != $mydid
  AND createdAt > (time::now() - $max_age)
  AND ...
```
Residual `author != $mydid` filter is fine (negation is non-sargable but cheap once the range is bounded).

### 1c. (Optional / deferred) Index on `repost` (issue #5)

Add as a check item, not part of v1. The current graph traversal `$mydid->(repost WHERE createdAt > ...)` is probably fine; revisit if `EXPLAIN` shows a scan.

```surql
-- CANDIDATE FOR LATER — only add if candidate-pool step is slow
DEFINE INDEX idx_repost_in_created ON TABLE repost FIELDS in, createdAt;
```

### 1d. Keep the two private aggregate views

```surql
DEFINE TABLE IF NOT EXISTS awr_post_count_view TYPE NORMAL AS
  SELECT count() AS postCount, in AS subject FROM posts GROUP BY in;
DEFINE TABLE IF NOT EXISTS awr_like_count_view TYPE NORMAL AS
  SELECT count() AS likeCount, out AS subject FROM like GROUP BY out;
```

**Issue #7 (write amplification): in production, monitor `like` insert latency.** If `awr_like_count_view` maintenance is the bottleneck at full scale, the fallback is per-request `SELECT count() FROM like WHERE out = $id GROUP ALL` (driven by `idx_like_out_target`) — slower reads, but no write cost. Decision deferred.

---

## 2. Query changes (in `additive-weighted-retrieval.surql`)

### STEP A — Separated seed collections

Split the seed set: collaborative filtering uses the bounded niche-first LIMIT, content-based uses the full `$max_seed_age` window.

```surql
-- COLLABORATIVE FILTERING SEED: niche-first, bounded at 128.
LET $collab_seed = (
  SELECT id, $lc AS likeCount FROM (
    SELECT id,
      ((SELECT VALUE likeCount FROM awr_like_count_view WHERE subject = $parent.id)[0] ?? 0) AS lc
    FROM post
    WHERE id IN $liked_posts          -- already filtered to posts only
  )
  ORDER BY likeCount ASC
  LIMIT 128
).id;

-- CONTENT-BASED SEED: unchanged, full pool within $max_seed_age.
LET $seed_posts = array::flatten([$liked_posts, $own_posts, $reposted_posts]);
LET $seed_tags  = array::distinct(array::flatten((SELECT tags  FROM $seed_posts WHERE tags).tags));
LET $seed_langs = array::distinct(array::flatten((SELECT langs FROM $seed_posts WHERE langs).langs));
LET $seed_links = array::distinct(array::flatten((SELECT links FROM $seed_posts WHERE links).links));
LET $seed_authors = array::distinct((SELECT author FROM $seed_posts WHERE author).author);
```

### STEP B — Bounded collaborative filtering

> **IMPLEMENTATION NOTE (2026-07-25):** The tuple-`IN` form below was
> discovered to be **invalid SurrealQL on 3.2** — `(out, target_type) IN
> (...)` produces a parse error (tuples are not a valid LHS of `IN`).
> Implementation uses the equivalent scalar decomposition:
> `WHERE out IN $collab_seed AND target_type = 'post' AND in != $mydid`.
> `idx_like_out_target` still matches on the leading `out` field; the
> `target_type = 'post'` becomes a cheap residual filter on the fetched rows.

Replace the open-ended STEP 1 with a bounded, indexed co-liker scan + over-fetch filter.

```surql
LET $curator_min_overlap = 2;
LET $curator_topk        = 64;       -- target (final list)
LET $curator_overfetch   = 128;      -- 2× target, drop rate is small
LET $curator_max_recent  = 1000;     -- recent_likes ceiling
LET $curator_recent_window = $max_seed_age;   -- policy: same window as seed mining

-- Co-likers of niche seed posts, with overlap_count.
LET $matching_likes = SELECT in AS curator, out FROM like
  WHERE (out, target_type) IN ($collab_seed, 'post')
    AND in != $mydid;

LET $co_likers_all = SELECT curator, array::len(array::distinct(posts)) AS overlap_count
  FROM (SELECT curator, array::group(out) AS posts FROM $matching_likes GROUP BY curator);

-- Over-fetch by overlap, then per-curator recent_likes via composite index.
LET $curator_pool = SELECT *,
  (SELECT count() FROM like
     WHERE in = $parent.curator
       AND createdAt > (time::now() - $curator_recent_window)
       AND target_type = 'post'
   GROUP ALL)[0].count AS recent_likes
FROM (
  SELECT * FROM $co_likers_all
  WHERE overlap_count >= $curator_min_overlap
  ORDER BY overlap_count DESC
  LIMIT $curator_overfetch
);

-- Final cut: filter by ceiling, cap at K. May return < K (acceptable).
LET $curators = SELECT curator, overlap_count, recent_likes FROM $curator_pool
  WHERE recent_likes <= $curator_max_recent
  ORDER BY overlap_count DESC
  LIMIT $curator_topk;

-- curator_score now uses LIVE recent_likes instead of $max_seed_age total.
LET $curator_scores_base = SELECT
  curator,
  <float>overlap_count / <float>recent_likes AS curator_score
FROM $curators;
```

> Fan-out bound: `128 niche posts × ~few hundred likers/post ≈ tens of thousands of rows`. Then 128 per-curator `recent_likes` index probes. Then 1 sort. No unbounded step remains.

### STEP C — Remaining collaborative filtering steps (unchanged)

`$followed_curator_scores`, dedup+concat, STEP 3 (`$curator_other_likes`), STEP 4 (normalised `collaborative_score`) — keep as-is. They're bounded because they iterate over `$curators` (≤64) and `$candidates` (≤`max_candidates`).

### STEP D — Candidate pool (use `is_top_level`)

```surql
LET $candidates = {
    LET $already_liked = (SELECT out FROM $mydid->(like WHERE
          createdAt > (time::now() - $max_age) AND target_type = 'post')).out;
    LET $already_reposted = (SELECT out FROM $mydid->(repost WHERE
          createdAt > (time::now() - $max_age))).out ?? [];

    RETURN SELECT
        id, author, tags, langs, links, createdAt,
        ((SELECT VALUE postCount FROM awr_post_count_view WHERE subject = $parent.author)[0] ?? 1) AS post_count,
        ((SELECT VALUE likeCount  FROM awr_like_count_view WHERE subject = $parent.id)[0] ?? 0) AS like_count
    FROM post
    WHERE is_top_level = true
        AND author != $mydid
        AND createdAt > (time::now() - $max_age)
        AND $already_liked CONTAINSNOT id
        AND $already_reposted CONTAINSNOT id
        AND ($min_likes = 0 OR id IN (SELECT VALUE subject FROM awr_like_count_view WHERE likeCount >= $min_likes))
    LIMIT $max_candidates;
};
```

### STEP E — Final scoring (unchanged)

`$scored_candidates`, threshold filter, `ORDER BY score DESC, createdAt DESC LIMIT $result_limit` — unchanged.

---

## 3. Python-side caching (TTL = 1 min)

In `server/algos/surreal_feed.py` (or wherever the feed callable lives):

```python
import asyncio, time
from collections import defaultdict

_cache: dict[tuple[str, tuple], tuple[float, list[str]]] = {}
_locks:  dict[str, asyncio.Lock] = defaultdict(asyncio.Lock)
_TTL_S = 60.0

async def get_feed(mydid: str, params: dict, compute) -> list[str]:
    key = (mydid, tuple(sorted(params.items())))   # issue #9: full param hash
    now = time.monotonic()

    cached = _cache.get(key)
    if cached and now - cached[0] < _TTL_S:
        return cached[1]

    # issue #11: single-flight — concurrent requests for the same key share one compute
    async with _locks[key]:
        cached = _cache.get(key)                   # double-check after acquiring
        if cached and now - cached[0] < _TTL_S:
            return cached[1]
        result = await compute()                   # runs the bounded query
        _cache[key] = (time.monotonic(), result)   # issue #10: TTL-only, no invalidation
        return result
```

Key points:
- **Key includes all params** (issue #9): weights, windows, thresholds, topk values — anything that flows into the SQL string. Sort the items so dict-equality is order-independent.
- **TTL only** (issue #10): no proactive invalidation on like/follow/unfollow. 1 min is the discovery-latency budget for fresh posts (issue #12).
- **Single-flight on miss** (issue #11): one in-flight compute per key; concurrent requests block on its result.
- **In-memory only** is fine for single-process; if multi-worker, swap `_cache`/`_locks` for Redis (`SET NX EX 60`).

---

## 4. Deferred checks (monitor in production)

These are explicitly **not addressed in v1** — flagged for revisit once load data exists:

| # | Check | Trigger |
|---|---|---|
| 5 | **`repost(in, createdAt)` index** | If `EXPLAIN` of `$already_reposted` shows a table scan, or candidate-pool latency grows with repost volume. |
| 7 | **`awr_*_view` write amplification** | If `like` insert latency rises at full ingest volume. Fallback: per-request indexed `count()` (slower reads, no write cost). |
| 8 | **`$max_seed_age` size for active users** | If the niche-first sort over `$liked_posts` is slow (active users with 5–10k likes). Mitigation: cheap pre-filter (e.g. drop own posts / likes older than 30d) before joining against `awr_like_count_view`. |

---

## 5. Implementation order

1. **Schema** (`definitions.rs`): add `target_type` field + 3 indexes + `is_top_level` field + composite `post` index.
2. **Backfill** (one-time): for existing `like`/`post` rows, run `UPDATE like SET target_type = meta::tb(out)` and `UPDATE post SET is_top_level = (root IS NONE)`.
3. **Query** (`additive-weighted-retrieval.surql`): apply STEP A–D changes.
4. **Validate** each rewritten stage with `EXPLAIN FULL` (run via `uv run --project feed-generator feed-generator/debug/run_surql.py`) — confirm:
   - co-liker scan uses `idx_like_out_target`
   - per-curator `recent_likes` uses `idx_like_in_created`
   - candidate pool uses `idx_post_toplevel_created`
5. **Python cache** in the feed callable.
6. **Tests** (`tests/test_additive_retrieval.py`): add fixtures for (a) > 128 liked posts to verify niche-first selection, (b) heavy likers hitting the `recent_likes` ceiling, (c) cache hit/miss + single-flight.
