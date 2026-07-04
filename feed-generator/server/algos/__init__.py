from . import feed
from .feed import LegacySkeletonBuilder
from .surreal_feed import SkeletonBuilder
from server import config
from server.logger import logger

# Legacy SQLite-backed algos, keyed by feed at:// URI. One global feed only.
algos: dict[str, LegacySkeletonBuilder] = {}
if feed.uri:
    algos = {
        feed.uri: feed.build_sqlite_feed_skeleton
    }

# Optional SurrealDB-backed algos, keyed by feed at:// URI. Each maps to a
# skeleton builder with the extended (cursor, limit, requester_did) signature.
# Lazily registered only when SURREAL_FEEDS is enabled and an author DID is set
# (the feed record must be published under that DID so the at:// URI resolves).
surreal_algos: dict[str, SkeletonBuilder] = {}
if config.SURREAL_FEEDS:
    try:
        from . import queries
        from .surreal_feed import build_surreal_feed_skeleton

        author_did = config.SURREAL_FEED_AUTHOR_DID
        if author_did:
            for rkey, feed_query in queries.QUERIES.items():
                feed_uri = f"at://{author_did}/app.bsky.feed.generator/{rkey}"
                surreal_algos[feed_uri] = build_surreal_feed_skeleton(
                    feed_uri, feed_query
                )
                logger.info("Registered surreal feed %s", feed_uri)
        else:
            logger.warning(
                "SURREAL_FEEDS is enabled but SURREAL_FEED_AUTHOR_DID is not set; "
                "no surreal feeds registered. Set it to the DID that publishes the "
                "feed records."
            )
    except Exception:
        logger.exception("Failed to register surreal feeds; surreal path disabled")

