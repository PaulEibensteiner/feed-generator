"""Generic SurrealDB-backed feed skeleton builder factory.

:func:`build_surreal_feed_skeleton` is the entry point registered in
``server/algos/__init__.py``. Given a feed's :class:`~server.algos.queries.FeedQuery`
it: runs the raw SQL (binding ``$feeduserdid`` for user-specific feeds), caches
the flat ordered post-id list under ``(feed_uri, requester_did)`` with a TTL,
slices by an offset cursor, converts record-ids back to AT URIs, and returns the
``{"cursor", "feed"}`` skeleton contract that ``app.py`` expects.

Cursor strategy: cursor = stringified byte offset into the cached id list;
``None``/end-of-list is signalled by the ``CURSOR_EOF`` sentinel.
"""

from __future__ import annotations

import time
from dataclasses import dataclass
from typing import Callable, Optional

from surrealdb import RecordID

from server import config, surreal
from server.algos import settings
from server.algos.queries import AdditiveWeightedVariables, FeedQuery
from server.logger import logger

CURSOR_EOF = "eof"

# Type of a feed-skeleton builder, matching the legacy handler signature but
# extended with the always-validated requester DID. Auth
# runs on every request so requester_did is always available, also for global
# feeds -- used for cache keying and, for user-specific feeds, $feeduserdid.
SkeletonBuilder = Callable[[Optional[str], int, str], dict]


@dataclass
class _CacheEntry:
    """Cached ordered list of post record-ids + its expiry timestamp."""

    post_ids: list[str]
    expires_at: float


class _FeedCache:
    """Tiny in-process TTL cache keyed by (feed_uri, requester_did).

    A single-process dev cache is enough; revisit Redis only when
    scaling. Keying includes requester_did so user-specific feeds cache
    correctly even though every request is authenticated.
    """

    def __init__(self, ttl_seconds: int) -> None:
        self._ttl = ttl_seconds
        self._store: dict[tuple[str, str], _CacheEntry] = {}

    def get(self, feed_uri: str, requester_did: str) -> Optional[list[str]]:
        """Return the cached id list for (feed_uri, requester_did) if fresh."""
        entry = self._store.get((feed_uri, requester_did))
        if entry is None:
            return None
        if time.monotonic() >= entry.expires_at:
            # Expired: drop and treat as miss.
            del self._store[(feed_uri, requester_did)]
            return None
        return entry.post_ids

    def set(self, feed_uri: str, requester_did: str, post_ids: list[str]) -> None:
        """Store id list with expiry = now + ttl."""
        self._store[(feed_uri, requester_did)] = _CacheEntry(
            post_ids=post_ids, expires_at=time.monotonic() + self._ttl
        )


_cache = _FeedCache(config.SURREAL_FEED_CACHE_TTL)


def build_surreal_feed_skeleton(
    feed_uri: str, feed_query: type[FeedQuery]
) -> SkeletonBuilder:
    """Return a skeleton-builder closure for one SurrealDB-backed feed.

    The returned callable has signature ``(cursor, limit, requester_did) ->
    {"cursor", "feed"}``, matching what ``app.py::get_feed_skeleton`` calls.
    The ``requester_did`` parameter is always passed (auth is mandatory on every
    request) but is only *used* when ``feed_query.uses_feeduserdid`` is True.

    Args:
        feed_uri: The full ``at://`` URI of this feed (used for cache keying).
        feed_query: The feed's SurrealQL definition (sql, var needs, limit).

    Returns:
        A skeleton builder callable for this feed.
    """

    def builder(cursor: Optional[str], limit: int, requester_did: str) -> dict:
        """Return one page of {cursor, feed} for this Surreal feed.

        Args:
            cursor: Opaque cursor from a previous page (an offset string), or
                None for the first page. The sentinel ``CURSOR_EOF`` short-
                circuits to an empty page.
            limit: Maximum number of feed items to return this page.
            requester_did: The authenticated requester's DID (always present;
                used for cache keying and ``$feeduserdid`` binding).
        """
        if cursor == CURSOR_EOF:
            return {"cursor": CURSOR_EOF, "feed": []}

        post_ids = _cache.get(feed_uri, requester_did)
        if post_ids is None:
            post_ids = _fetch_post_ids(feed_uri, feed_query, requester_did)
            _cache.set(feed_uri, requester_did, post_ids)

        offset = _decode_cursor(cursor)

        page_ids = post_ids[offset : offset + limit]
        next_offset = offset + len(page_ids)

        feed = [{"post": surreal.record_id_to_at_uri(pid)} for pid in page_ids]

        next_cursor: Optional[str]
        if next_offset >= len(post_ids):
            next_cursor = CURSOR_EOF
        else:
            next_cursor = str(next_offset)

        logger.debug(
            "surreal feed %s page offset=%d -> %d items (next=%s)",
            feed_uri,
            offset,
            len(feed),
            next_cursor,
        )
        return {"cursor": next_cursor, "feed": feed}

    return builder


def _decode_cursor(cursor: Optional[str]) -> int:
    """Decode an offset cursor, validating its shape.

    Args:
        cursor: None for the first page, or a numeric string offset.

    Returns:
        The non-negative integer offset.

    Raises:
        ValueError: If the cursor is not a valid offset string (lets app.py
            translate that into a 400 Malformed cursor).
    """
    if cursor is None:
        return 0
    try:
        offset = int(cursor)
    except ValueError as exc:
        raise ValueError("Malformed cursor") from exc
    if offset < 0:
        raise ValueError("Malformed cursor")
    return offset


def _fetch_post_ids(
    feed_uri: str, feed_query: type[FeedQuery], requester_did: str
) -> list[str]:
    """Run the feed's SurrealQL and flatten the result to a list of post ids.

    Binds ``$feeduserdid`` to the requester's DID in indexer record-id key form
    (``did:<key>``) when ``feed_query.uses_feeduserdid`` is True.

    For feeds using :class:`AdditiveWeightedVariables`, the requester's stored
    per-feed settings (``awr_settings`` table, see ``server.algos.settings``)
    are used in place of the bare model defaults, falling back to those
    defaults when the requester has no stored row yet.

    Args:
        feed_uri: Full ``at://`` URI of the feed (used to key stored settings).
        feed_query: The feed definition (sql + var needs).
        requester_did: The requester DID (only used if user-specific).

    Returns:
        Ordered list of ``post:<rkey>_<didkey>`` record id strings.
    """
    query = feed_query.model_construct()

    if isinstance(query.variables, AdditiveWeightedVariables):
        variables_model = settings.get_additive_weighted_variables(
            feed_uri, requester_did
        )
    else:
        variables_model = query.variables

    variables: dict[str, str] = variables_model.model_dump(mode="json")

    variables.update({"feeduserdid": surreal.did_to_full_key(requester_did)})

    result_list = surreal.query(query.sql, variables)
    if not result_list:
        logger.warning("surreal query returned no rows for feed")
        return []

    try:
        for result in result_list:
            assert isinstance(result, RecordID)
        post_ids = [str(result) for result in result_list]
    except Exception as exc:
        logger.exception("Failed to flatten surreal query result to post ids")
        return []
    return post_ids
