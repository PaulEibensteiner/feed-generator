# SurrealDB Schema & Query Reconciliation

This document records the reconciled SurrealQL schema and query contract for the
Python feed generator, derived empirically in **Phase 1** against a live,
partially-indexed `atp`/`atp` database (fed by `indexer/`).

## Connection

- Namespace (`NS`): `atp`
- Database (`DB`): `atp`
- Auth: root user (`SURREAL_USER` / `SURREAL_PASS`, e.g. `root` / `surrealroot`).

## Tables written by the Rust indexer

Indexer source: `indexer/src/database/definitions.rs`, `handlers.rs`.

| Table      | Type      | Pseudo-fields                                                                                                  |
|------------|-----------|----------------------------------------------------------------------------------------------------------------|
| `did`      | NORMAL    | `handle`, `displayName`, `description`, `createdAt`, `seenAt`, `labels`, ...                                  |
| `post`     | NORMAL    | `author` (`did:plc_<...>`), `text`, `createdAt`, `langs`, `tags`, `links`, `mentions`, `reply` root/parent    |
| `feed`     | NORMAL    | generator records                                                                                              |
| `list`     | NORMAL    | list records                                                                                                   |
| `follow`   | RELATION  | `did` → `did`,   `createdAt`, composite id `<rkey>_<didkey>`                                                   |
| `like`     | RELATION  | `did` → `post\|feed\|list\|starterpack\|labeler`, `createdAt`, id `<rkey>_<didkey>`                            |
| `repost`   | RELATION  | `did` → `post`, `createdAt`                                                                                    |
| `posts`    | RELATION  | `did` → `post` (top-level posts only; replies excluded)                                                        |
| `replies`  | RELATION  | `did` → `post` (reply posts)                                                                                   |
| `quotes`   | RELATION  | `post` → `post`                                                                                                |
| `replyto`  | RELATION  | `post` → `post`                                                                                                |
| `block`    | RELATION  | `did` → `did`                                                                                                  |

## `catch-up` feed query (MVP)

Semantics: posts that recently accumulated likes, ranked most-recent-like-first, capped
at 1000 candidates (matches skyfeed's hard ceiling). Global feed → no bound variables.

```surrealql
LET $liked_posts = SELECT count() AS likeCount, out AS subject, math::max(createdAt) AS latestLike
FROM like
GROUP BY subject
ORDER BY latestLike DESC
LIMIT 1000;

SELECT subject FROM $liked_posts
WHERE subject IS NOT NONE AND record::table(subject) = "post";
```

Notes / deviations from a naive port of `queries.dart`:
- `record::table(subject) = "post"` filters out likes targeting feeds/lists/labelers
  (without this, `record::table()` fails on NULL subjects and the post-set would be
  polluted by `feed:`/`labeler:` records).
- SurrealDB has **no `HAVING`** clause, so the filter moves into a second `SELECT`.
- The final result is a flat list of `post:` record-ids; the Python server converts each
  back to an AT URI and paginates via an offset cursor with an in-memory TTL cache
  (see `server/surreal.py::record_id_to_at_uri`).

## DID ↔ record-id key encoding

Mirrors `indexer/utils.rs::did_to_key` / `unsafe_user_key_to_did` (ported from skyfeed
`surrealdb.dart::didToKey`):

- `did:plc:<hex>`            → `plc_<hex>`        (e.g. `did:plc:abc` → `plc_abc`)
- `did:web:<host.with.dots>` → `web_<host_with_underscore_dots>` (dots `_`, hyphens `__`)
- inverse: `plc_` → `did:plc:`, `web_` → `did:web:`, then `__` → `-`, `_` → `.`

Record-id keys are `<rkey>_<didkey>`. For posts:

```
post:3k2usiflqtd22_plc_xav3zyko74nb5mwr4cng6ngo
        └── rkey ──┘ └── didkey ──┘
            3k2usiflqtd22   plc_xav3zyko74nb5mwr4cng6ngo
```

→ AT URI `at://did:plc:xav3zyko74nb5mwr4cng6ngo/app.bsky.feed.post/3k2usiflqtd22`.
