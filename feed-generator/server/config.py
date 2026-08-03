import os
import logging
from typing import Optional

from dotenv import load_dotenv

from server.logger import logger

load_dotenv()

SERVICE_DID = os.environ.get("SERVICE_DID")
HOSTNAME = os.environ.get("HOSTNAME")

if not HOSTNAME:
    raise RuntimeError('You should set "HOSTNAME" environment variable first.')

if not SERVICE_DID:
    SERVICE_DID = f"did:web:{HOSTNAME}"


SQLITE_FEED_URI = os.environ.get("SQLITE_FEED_URI")


def _get_bool_env_var(value: Optional[str]) -> bool:
    if value is None:
        return False

    normalized_value = value.strip().lower()
    if normalized_value in {"1", "true", "t", "yes", "y"}:
        return True

    return False


IGNORE_ARCHIVED_POSTS = _get_bool_env_var(os.environ.get("IGNORE_ARCHIVED_POSTS"))
IGNORE_REPLY_POSTS = _get_bool_env_var(os.environ.get("IGNORE_REPLY_POSTS"))

# --- SurrealDB-backed feeds (see docs/surreal_schema.md) ----------------------
# When SURREAL_FEEDS is truthy the server registers the SurrealQL-backed feed
# algos (e.g. catch-up) on top of the legacy SQLite algos. When falsy the whole
# surreal path stays dormant so the old python-only path still works.
SURREAL_FEEDS = _get_bool_env_var(os.environ.get("SURREAL_FEEDS"))
SURREAL_URL = os.environ.get("SURREAL_URL", "ws://127.0.0.1:8000/rpc")
SURREAL_NS = os.environ.get("SURREAL_NS", "atp")
SURREAL_DB = os.environ.get("SURREAL_DB", "atp")
SURREAL_USER = os.environ.get("SURREAL_USER", "root")
SURREAL_PASS = os.environ.get("SURREAL_PASS", "surrealroot")
SURREAL_FEED_CACHE_TTL = int(os.environ.get("SURREAL_FEED_CACHE_TTL", "60"))
# DID (did:plc:.. or did:web:..) that publishes the surreal feed records via
# publish_feed.py. Feed at:// URIs are built as at://<this>/app.bsky.feed.generator/<rkey>.
SURREAL_FEED_AUTHOR_DID = os.environ.get("SURREAL_FEED_AUTHOR_DID")

# Comma-separated DIDs allowed to use this feed generator's authenticated endpoints.
AUTHORIZED_USER_DIDS = tuple(
    did.strip()
    for did in os.environ.get("AUTHORIZED_USER_DIDS", "").split(",")
    if did.strip()
)
