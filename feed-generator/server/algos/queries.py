"""Per-feed SurrealQL query strings, keyed by feed URI suffix.

These ports the intent of skyfeed's ``queries.dart`` (the verbatim SurrealQL
strings that are language-agnostic).
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class FeedQuery:
    """Definition of one SurrealDB-backed feed.

    Attributes:
        sql: The raw SurrealQL statement (single statement so the blocking
            client returns its result unambiguously; uses a subquery rather than
            ``LET``+multi-statement).
        uses_feeduserdid: If True, ``$feeduserdid`` appears in ``sql`` and must
            be bound to the requester's DID in indexer record-id key form
            (``did:<key>``) before sending. Global feeds have this False.
        limit: Hard ceiling on candidate rows the query returns before the
            Python layer paginates. Matches skyfeed's per-feed LIMIT (1000).
        description: Human-readable note for ``docs/surreal_schema.md`` readers.
    """

    sql: str
    uses_feeduserdid: bool
    limit: int
    description: str


# Global feed. Posts that recently accumulated likes, ranked most-recent-like
# first, capped at 1000 candidates (matches skyfeed's hard ceiling). No per-user
# variables. See docs/surreal_schema.md for why the broken like_count_view is
# bypassed and the filter moved into a subquery (SurrealDB has no HAVING).
CATCHUP_QUERY = FeedQuery(
    sql=(
        "SELECT subject, likeCount FROM like_count_view WHERE likeCount > 1 AND"
        " subject.createdAt > (time::now() - 24h) AND record::table(subject) = 'post'"
        " order by likeCount desc limit 1000;"
    ),
    uses_feeduserdid=False,
    limit=1000,
    description=(
        "Global catch-up feed: posts with recent likes, most-recent-like first. "
        "MVP feed; no per-user variables."
    ),
)

# Feed registry keyed by the feed rkey (last path segment of the at:// URI).
# app.py / __init__.py build the full feed URI from config.SERVICE_DID + rkey.
QUERIES: dict[str, FeedQuery] = {
    "catch-up": CATCHUP_QUERY,
}
