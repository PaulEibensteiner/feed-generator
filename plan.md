# Plan: SurrealDB-Backed Bluesky Feed Generator (Python)

## TL;DR
Split the current single-process Python app (firehose→SQLite + feed serving) into two
services: (1) run the skyfeed **Rust indexer** (Jetstream → SurrealDB) as the graph-DB
populator, and (2) keep the **Python feed server** but repoint it at SurrealDB, where it
executes the SurrealQL query strings from `docs/skyfeed-dev/feed-generator/lib/queries.dart`
verbatim (per-feed), caches results with an in-memory TTL cache, and paginates. MVP scope =
one global feed (`catch-up`).

## Answer to "keep Python or switch language?"
**Keep Python.** The skyfeed "feed generator" surface is just an HTTP wrapper that runs
SurrealQL *strings* + caches + paginates. There is no Dart/Rust feed-serving logic to reuse
— only `queries.dart`'s query strings matter, and those port verbatim (they are SurrealQL,
language-agnostic). The genuinely substantial/non-trivial code is the **indexer** (full
network graph into SurrealDB) — re-implementing it in Python = large effort, high risk of
schema/rkey/DID-keying bugs, zero benefit over the mature Rust indexer. Decision: run Rust
indexer as-is; keep Python for serving.

## Critical reference findings (read these files during impl)
- `docs/skyfeed-dev/feed-generator/lib/queries.dart` — the 10 SurrealQL query strings to run.
- `docs/skyfeed-dev/indexer-rust/src/database/definitions.rs` — `init()` defines NS `atp`,
  DB `atp`, all tables, graph edges, and *_count_view tables. SCHEMA matches what the
  Rust indexer writes.
- `docs/skyfeed-dev/indexer/lib/process_graph_operation.dart` — shows rkey/DID→key encoding,
  edge names, and the `RELATE` statements. SAME conventions the Rust indexer follows.
- `docs/skyfeed-dev/indexer/lib/surrealdb.dart` — `didToKey()`: `did:plc:xxx`→`did:plc_xxx`,
  `did:web:a.b`→`did:web_a_b` (dots→_, hyphens→__). Needed to convert requester DID into
  the record-id form the queries expect ($feeduserdid).
- `server/data_stream.py`, `server/data_filter.py`, `server/database.py` — current in-process
  SQLite+peewee indexer. Being decommissioned (left dormant, see Decisions).
- `server/algos/feed.py` (#1 handler), `server/algos/__init__.py` (algos dict {uri:handler}),
  `server/app.py` (Flask getFeedSkeleton), `server/auth.py` (validate_auth→requester_did),
  `server/config.py` — the slots the new code plugs into. Same request/contract preserved.

## Schema/query reconciliation (IMPORTANT — discovered during research)
`queries.dart` references fields that DON'T exist on the cloned indexer's view definitions:
- `like_count_view`: queries expect `subject` + `likeCount`; Rust view produces `out` + `c`.
- `repost`-derived views: similar aliasing mismatch.
Resolution options (decide during Phase 1, see Decisions):
  (A) Redefine `like_count_view` to alias `out AS subject` and `c AS likeCount` — keeps
      queries.dart verbatim. RECOMMENDED (matches "exact behavior").
  (B) Re-author the relative query strings only to read `out`/`c`. Diverges from "exact".
Also note: `art-new` uses `hashtag:art`/`->usedin` but hashtag indexing is commented out in
the Dart indexer and absent in Rust → `art-new` cannot work without extra work (out of MVP).

## Cursor/pagination note
Skyfeed queries already `... LIMIT 1000` and ORDER BY createdAt. Pagination strategy:
run query once, cache the full ordered id list under (feed_uri, [feeduserdid]) with TTL,
slice [offset, offset+limit], return cursor = encoded offset; emit sentinel when exhausted.
This matches skyfeed behavior. No SQL LIMIT/OFFSET inside the queries needed.

## Per-feed query parameter contract
Each query string in queries.dart is a multi-statement script. Some use `$feeduserdid`
(user-specific feeds). Before sending to SurrealDB, bind variables:
- `$feeduserdid` ← convert requester_did (from auth.py) via didToKey() to record-id form.
- MVP `catch-up` has NO variables — simplest possible.

## Decisions
- Indexer: copy skyfeed Rust indexer (`docs/skyfeed-dev/indexer-rust`) into a top-level
  `indexer/` folder within the main repo, then build & run from there (Jetstream →
  SurrealDB). The user will heavily edit it in future, so it must be in-repo, not under
  docs. The pristine docs/ copy stays as upstream reference.
- MVP: ONE global feed (`catch-up`) end-to-end, then expand. Global feeds are cacheable and
  need no per-user logic for ranking — fastest path to a working pipeline. NOTE: every
  request is still authenticated (see next).
- Authentication: `validate_auth` runs on EVERY `getFeedSkeleton` request — global feeds
  included. No anonymous access. This keeps the flow uniform and ensures `requester_did` is
  always available (also used for cache keying and, for user-specific feeds, `$feeduserdid`).
- SurrealDB: official Docker image, local. Needs recent version (2.x).
- Cache: in-memory TTL keyed by (feed_uri, requester_did) so per-user feeds cache correctly
  even with mandatory auth. Single-process dev; revisit Redis only if scaling.
- Existing Python firehose/SQLite stack: leave dormant/disabled (config-gated), NOT deleted,
  so the repo stays capable of the old python-only path. New path gated by a SURREAL config.
- View aliasing reconciliation: Option A (adjust view definitions if needed) so queries.dart
  stays verbatim. To be confirmed by running a query against an indexed DB in Phase 1.

## Steps (phased)

### Phase 0 — Infrastructure (parallel-able with Phase 1 reads)
1. Add SurrealDB via Docker to the repo: a `docker-compose.surreal.yml` (or extend any
   existing compose) running `surrealdb/surrealdb:latest`, `start --user root --pass $PASS
   --bind 0.0.0.0:8000 rocksdb:/data`, persisting a volume. Use the workspace
   "linux start docker" task to start docker daemon first.
2. Promote the Rust indexer out of docs and into the repo proper BEFORE building/running:
   copy `docs/skyfeed-dev/indexer-rust/` → top-level `indexer/` (its own self-contained
   Cargo project). It will be heavily edited in the future, so it must live in the main
   repository rather than under `docs/`. Leave `docs/skyfeed-dev/indexer-rust/` as the
   pristine upstream reference. Add a short note to `indexer/README.md` documenting origin.
3. Build & run the Rust indexer from the new top-level `indexer/` folder:
   `cd indexer && cargo build --release` then `./target/release/indexer` with SurrealDB
   endpoint creds, mode `full` for a historical back-fill then continuous Jetstream
   indexing. (Long-running background service.)
4. Let it index until `like`, `post`, `repost` tables are populated enough to test (at least
   the catch-up threshold of ~68 likes). Verify with sanity SurrealQL: `SELECT count()
   FROM like GROUP ALL;` etc. AS LONG AS step 3 is not done, Phase 1 and everything that
   depends on it cannot proceed — flag this to the user.

### Phase 1 — Reconcile schema vs queries.dart (BLOCKS Phase 2)
4. Against a partially-indexed DB, run the `catch-up` query string verbatim and observe
   whether `subject`/`likeCount` resolve. If error/empty:
   - Option A: re-DEFINE `like_count_view` to alias `out AS subject, c AS likeCount`
     (`DEFINE TABLE like_count_view ... AS SELECT count() AS likeCount, out AS subject
     FROM like GROUP BY out;`) then test the query again. Document wherever dart queries
     expect names the indexer doesn't provide.
   - Confirm: does the Rust indexer follow the same edge names the queries assume
     (`->like`, `->follow`, `->repost`, `->posts`, `meta::tb(out)`)? Validate empirically.
5. Record the reconciled view DDL + any per-feed notes into a new `docs/surreal_schema.md`.

### Phase 2 — Python SurrealDB client + feed module (depends on Phase 1)
6. Add Python client dependency. Decision point (see Further Considerations): use official
   `surrealdb` PyPI package (async, active) — verify it supports multi-statement LET scripts
   + variable binding before committing. Add to pyproject.toml (no version pin per user
   convention; rely on uv.lock).
7. New module `server/surreal.py`: lazy singleton connection (NS=`atp`, DB=`atp`), signin
   from env, `query(sql, vars)` helper with logging on failure. Config-driven (bails if
   Surreal disabled so old path still works).
8. New `server/algos/surreal_feed.py`: a generic factory that, given (feed_uri, raw_sql,
   uses_feeduserdid, cursor_strategy), returns a feed-skeleton builder matching the contract
   in `feed.py`. It runs the raw SQL (with didToKey-converted requester_did if needed),
   flattens the result to a list of post record-ids, applies the TTL cache, slices by offset
   cursor, returns {cursor, feed:[{"post": <at-uri>}]}.
8a. Rename the existing top-level handler function (`server/algos/feed.py::handler`) to a
    maximally descriptive name before adding the new one — e.g. `build_sqlite_feed_skeleton`
    (old) and `build_surreal_feed_skeleton` (new). This disambiguates the two strategies and
    makes the server/algos/__init__.py registry self-documenting. Update the single call
    site in `server/algos/__init__.py` and references in `tests/test_feed_e2e.py`.
9. Port `didToKey()` (from `surrealdb.dart`) to Python in `server/surreal.py` so
   requester_did → record-id `did:plc:...` form for `$feeduserdid`.
10. Convert the queried SurrealDB record-id (`post:<rkey>_<didkey>`) back to an AT URI
    (`at://<did>/app.bsky.feed.post/<rkey>`). Add `record_id_to_at_uri()` in surreal.py
    (inverse of indexer logic in process_graph_operation.dart / atUriToPostId).

### Phase 3 — Register feed + wire endpoints (depends on Phase 2)
11. New registry: `server/algos/__init__.py` must support BOTH old algo dict and a new
    surreal-feed registry mapping feed URIs to their renamed skeleton-builder callables.
    Read queries from queries.dart (port the dart map to a Python dict in a new
    `server/algos/queries.py`) keyed by per-feed URI suffix.
12. For MVP register ONE feed (`catch-up`) as a surreal feed under its new descriptive name.
    Resolve its at-uri (publish via existing `publish_feed.py` with RECORD_NAME=catch-up).
    Gate by env (SURREAL_FEEDS enabled). Non-surreal feed still works when disabled.
13. Update `server/app.py` `get_feed_skeleton`: the builder signature needs requester_did
    (always validated by auth.py on every request — see Decision). Pass it through to the
    algo for user-specific feeds. Keep `describe_feed_generator` listing all registered feed
    URIs (works as-is).

### Phase 4 — Verification
14. Unit tests (pytest, extend tests/): mock SurrealDB connection; assert
    (a) didToKey round-trips, (b) record_id_to_at_uri inverse, (c) cursor slicing logic,
    (d) TTL cache hit/miss/expiry, (e) `$feeduserdid` bound for user-specific query strings,
    (f) global query has no bound var. Follow existing tests/test_feed_e2e.py patterns.
15. Integration smoke test (manual/grpc) against live SurrealDB+indexer: hit
    `/xrpc/app.bsky.feed.getFeedSkeleton?feed=<catch-up-uri>&limit=20`, assert valid post
    uris are returned, pagination cursor works across 2 pages, and an authenticated request
    returns the same (catch-up ignores did but auth must pass). Use a debug notebook cell
    per user-env-note to run the SurrealQL query by hand and eyeball the rows.
16. Pylance type-check everything (per user instruction: use Pylance, not py_compile).
17. Run `uv run pytest`; ensure no regression in the existing 2 e2e tests.

### Phase 5 — Expand (post-MVP, out of plan scope unless approved)
18. Add remaining global feeds: whats-warm, whats-reposted, feed-of-feeds, catch-up-weekly.
19. Add user-specific feeds: discover, mutuals, only-posts, re-plus-posts (needs
    requester_did plumbing through cursor and a cache keyed by did).
20. Investigate `art-new` hashtag indexing if desired (requires extra indexer work).

## Relevant files
- `server/app.py` — Flask routes; pass requester_did into algo (steps 12-13).
- `server/algos/__init__.py` — algos registry; extend to support surreal feeds (step 11).
- `server/algos/feed.py` — reference skeleton-builder signature/contract to mimic; rename
  `handler` → descriptive name as part of step 8a (also update call site in
  `server/algos/__init__.py` and refs in `tests/test_feed_e2e.py`).
- `server/auth.py` — `validate_auth()` already returns requester_did (use as-is).
- `server/config.py` — add SURREAL_* env knobs (step 7), keep FEED_URI gating.
- `docs/skyfeed-dev/feed-generator/lib/queries.dart` — source of SurrealQL strings (step 11).
- `docs/skyfeed-dev/indexer/lib/surrealdb.dart` — `didToKey()` to port (step 9).
- `docs/skyfeed-dev/indexer/lib/process_graph_operation.dart` — `atUriToPostId()` inverse
  logic for record_id_to_at_uri() (step 10).
- `docs/skyfeed-dev/indexer-rust/src/database/definitions.rs` — schema + views
  (Phase 1 reconciliation reference).
- `pyproject.toml` — add `surrealdb` client (step 6).
- NEW `server/surreal.py`, `server/algos/surreal_feed.py`, `server/algos/queries.py`,
  `docs/surreal_schema.md`, `docker-compose.surreal.yml`.

## Verification
1. Phase 1: `SELECT * FROM like_count_view LIMIT 1;` shows `subject`+`likeCount` columns.
2. Phase 1: `catch-up` query string returns rows when run directly in a debug notebook cell.
3. Phase 4 #16: Pylance reports 0 errors across all new/modified server/ files.
4. Phase 4 #17: `uv run pytest` passes (existing 2 e2e + new mocked-SurrealDB tests).
5. Phase 4 #15: end-to-end HTTP smoke against live DB succeeds with pagination.

## Further Considerations
1. Python SurrealDB client choice — recommend the official `surrealdb` package (async, WS/
   HTTP, supports query vars and multi-statement scripts). Must verify in Phase 0/2 that it
   handles `LET $x = (…); …; SELECT …;` multi-statement scripts and string-bound vars —
   if not, fall back to executing statements via the HTTP `/sql` endpoint with SurrealDB
   2.x. Option A official pkg / Option B raw HTTP client / Option C asyncio websocket.
2. Auth requirement for global feeds: Bluesky clients send a JWT but getFeedSkeleton for
   public feeds may be called unauthenticated by the AppView/relay. DECIDED: keep
   `validate_auth` mandatory on every request anyway (uniform flow; requester_did always
   available). TRADEOFF: if a relay/AppView calls without a JWT, those requests 401 and the
   feed won't surface there. Acceptable for this project. If that changes, add an opt-in
   per-feed "allow anonymous" flag later.
3. Indexing scale/time: full historical back-fill of the network graph into SurrealDB/
   RocksDB is LARGE (billions of edges) and will take a long time + lots of disk. For MVP
   verification you may instead seed a small subset (a few thousand follows/likes via the
   historical indexer's HISTORICAL_INDEXER_IGNORE-style scoping) before declaring the feed
   "live". Confirm acceptable data freshness vs. back-fill duration tradeoff.
4. Indexer in-repo: since `indexer/` is now part of the main repo and will be heavily
   edited, decide whether it keeps its own .git history/origin (subtree) or is absorbed as
   plain files (lose upstream-tracking). Recommend: absorb as plain files now; if you later
   want upstream sync, set it up via `git subtree`/`git remote` then.
