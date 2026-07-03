
## View reconciliation (Phase 1 — IMPORTANT)

**Problem.** The indexer's view definitions use `->out.id AS out`, which is wrong for
this schema: on SurrealDB relation tables the target is the direct `out` field, not a
graph edge named `out`. The materialized views therefore produce `out: []`.

```surrealql
// BROKEN (shipped in definitions.rs)
DEFINE TABLE like_count_view TYPE NORMAL AS
  SELECT count() AS c, ->out.id AS out FROM like GROUP BY out;
```

**Decision: Option A (keep queries.dart verbatim — they read `subject`/`likeCount`).**

The corrected view aliases the native `out` field directly:

```surrealql
DEFINE TABLE like_count_view TYPE NORMAL AS
  SELECT count() AS likeCount, out AS subject FROM like GROUP BY subject;
```

(`/out` is a direct attribute of every `like` edge record in SurrealDB's relation-table
model, so `->out.id` is redundant *and* wrong — it tries to traverse an edge called `out`.)

The six `*_count_view` tables should be redefined with this corrected aliasing:

```surrealql
DEFINE TABLE OVERWRITE like_count_view      TYPE NORMAL AS SELECT count() AS likeCount,      out AS subject FROM like     GROUP BY subject;
DEFINE TABLE OVERWRITE repost_count_view    TYPE NORMAL AS SELECT count() AS repostCount,    out AS subject FROM repost   GROUP BY subject;
DEFINE TABLE OVERWRITE reply_count_view     TYPE NORMAL AS SELECT count() AS replyCount,     out AS subject FROM replyto  GROUP BY subject;
DEFINE TABLE OVERWRITE quote_count_view     TYPE NORMAL AS SELECT count() AS quoteCount,     out AS subject FROM quotes   GROUP BY subject;
DEFINE TABLE OVERWRITE following_count_view TYPE NORMAL AS SELECT count() AS followingCount, in  AS subject FROM follow   GROUP BY subject;
DEFINE TABLE OVERWRITE follower_count_view  TYPE NORMAL AS SELECT count() AS followerCount,  out AS subject FROM follow   GROUP BY subject;
```

> ⚠️ Redefining a `TYPE NORMAL` (materialized) view re-materialises all rows; against
> a large database this is slow (the `like_count_view` over ~56k likes took ~2 min).

## Status: FIXED (2026-07-02)

The bug was patched in both places:

1. **Source** — `indexer/src/database/definitions.rs` now emits the corrected aliasing
   (`count() AS <X>Count`, `out`/`in AS subject`) at `init()` time, so fresh databases
   get the right DDL from the start.

2. **Existing DB** — all six `*_count_view` tables were re-materialized against the live
   `atp`/`atp` database via `REMOVE TABLE` + `DEFINE TABLE` (run one at a time, ordered
   smallest-source-first because a single `DEFINE TABLE OVERWRITE` batch over all views
   timed out after 10 min without returning a response). Measured per-view costs:

   | View                  | Source rows | Re-materialize time |
   |-----------------------|-------------|---------------------|
   | `quote_count_view`    | 799         | ~0.1 s              |
   | `reply_count_view`*   | 4 994       | ~6.7 s (batch of 4) |
   | `following_count_view`* | 4 803     | (same batch)        |
   | `follower_count_view`* | 4 803      | (same batch)        |
   | `repost_count_view`*  | 9 453       | (same batch)        |
   | `like_count_view`     | 56 344      | ~2 min              |

   *\*batched into one ~6.7 s request.* `DEFINE TABLE OVERWRITE ...` and
   `REMOVE TABLE` + `DEFINE TABLE ...` are functionally equivalent for this; REMOVE+
   DEFINE was used so each view commits independently and a slow view can't roll back
   the others.

Verified post-fix:
- `INFO FOR DB` shows all six views with the corrected aliasing.
- `SELECT subject, likeCount FROM like_count_view ...` returns the shape `queries.dart`
  expects verbatim (`subject` + `likeCount`), where it previously returned `out: []`.

The Python catch-up query still aggregates `like` directly (a single subquery) rather
than reading the materialized view — it is faster than hitting the view and avoids
coupling the hot path to view freshness — but the view is now correct for the remaining
Phase 5 feeds that reference it.