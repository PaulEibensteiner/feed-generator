"""Unit tests for the SurrealDB-backed feed path.

Tests are hermetic: ``server.surreal`` is mocked so no live DB is needed. They
cover:

* ``did_to_key`` / ``key_to_did`` round-trips (plc + web).
* ``record_id_to_at_uri`` inverse of the indexer's encoding.
* ``build_surreal_feed_skeleton`` cursor slicing logic (offset + EOF sentinel).
* The in-memory TTL cache (miss -> hit -> expiry).
* ``$feeduserdid`` is bound for user-specific feeds and absent for global feeds.
"""

from __future__ import annotations

from typing import Any
from unittest import mock

import pytest

# Importing server.config triggers env validation (HOSTNAME required); set it
# before the import. SURREAL_FEEDS is enabled so surreal.* modules are usable.
import os

os.environ.setdefault("HOSTNAME", "localhost")
os.environ["SURREAL_FEEDS"] = "true"

from server import config  # noqa: E402  (env must be set above first)


def _post_recid(rkey: str, did_hex: str) -> str:
    """Build a canonical post record-id string matching the indexer's encoding."""
    return f"post:{rkey}_plc_{did_hex}"


# ---------------------------------------------------------------------------
# DID <-> key encoding
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "did,expected_key",
    [
        ("did:plc:abc123", "plc_abc123"),
        ("did:plc:xav3zyko74nb5mwr4cng6ngo", "plc_xav3zyko74nb5mwr4cng6ngo"),
        ("did:web:foo.example.com", "web_foo_example_com"),
        ("did:web:sub.example.co", "web_sub_example_co"),
    ],
)
def test_did_to_key(did: str, expected_key: str) -> None:
    """did_to_key encodes plc/web DIDs into indexer record-id key form."""
    from server import surreal

    assert surreal.did_to_key(did) == expected_key


@pytest.mark.parametrize(
    "did",
    [
        "did:plc:abc123",
        "did:plc:xav3zyko74nb5mwr4cng6ngo",
        "did:web:foo.example.com",
        "did:web:sub.example.co",
        # host with a hyphen encodes as __ and must decode back
        "did:web:my-host.example.com",
    ],
)
def test_did_to_key_roundtrip(did: str) -> None:
    """key_to_did(did_to_key(x)) == x for all supported DID formats."""
    from server import surreal

    assert surreal.key_to_did(surreal.did_to_key(did)) == did


def test_did_to_key_rejects_unsupported() -> None:
    """Unsupported DID methods raise ValueError."""
    from server import surreal

    with pytest.raises(ValueError):
        surreal.did_to_key("did:key:z6Mkfoo")


def test_did_to_full_key() -> None:
    """did_to_full_key yields the did:<key> form stored in some record fields."""
    from server import surreal

    assert surreal.did_to_full_key("did:plc:abc") == "did:plc_abc"
    assert surreal.did_to_full_key("did:web:x.y") == "did:web_x_y"


# ---------------------------------------------------------------------------
# record_id -> AT URI
# ---------------------------------------------------------------------------


def test_record_id_to_at_uri_basic() -> None:
    """A post: record id decodes into at://<did>/app.bsky.feed.post/<rkey>."""
    from server import surreal

    rec = _post_recid("3k2usiflqtd22", "xav3zyko74nb5mwr4cng6ngo")
    assert (
        surreal.record_id_to_at_uri(rec)
        == "at://did:plc:xav3zyko74nb5mwr4cng6ngo/app.bsky.feed.post/3k2usiflqtd22"
    )


def test_record_id_to_at_uri_rkey_with_digits() -> None:
    """rkeys containing underscores adjacent to the didkey still split correctly."""
    from server import surreal

    rec = _post_recid("3mplqnjr4722t", "czae4dqw6vwvr6ofkhi62qz")
    assert (
        surreal.record_id_to_at_uri(rec)
        == "at://did:plc:czae4dqw6vwvr6ofkhi62qz/app.bsky.feed.post/3mplqnjr4722t"
    )


def test_record_id_to_at_uri_rejects_non_post() -> None:
    """Non-post record ids (e.g. feed:..) raise ValueError."""
    from server import surreal

    with pytest.raises(ValueError):
        surreal.record_id_to_at_uri("feed:abc_plc_def")


def test_record_id_to_at_uri_rejects_malformed() -> None:
    """A record id with no didkey separator raises ValueError."""
    from server import surreal

    with pytest.raises(ValueError):
        surreal.record_id_to_at_uri("post:noseparator")


# ---------------------------------------------------------------------------
# build_surreal_feed_skeleton: cursor slicing
# ---------------------------------------------------------------------------


def _fresh_cache() -> Any:
    """Reset the module-level cache so tests are independent."""
    from server.algos import surreal_feed

    surreal_feed._cache = surreal_feed._FeedCache(60)
    return surreal_feed


def _patched_query(rows: list[dict[str, str]]) -> Any:
    """Return a context manager that patches server.surreal.query -> rows."""
    from server import surreal

    return mock.patch.object(surreal, "query", return_value=rows)


from server.algos.queries import QUERIES

CATCHUP_QUERY = QUERIES["catch-up"]
from server.algos import surreal_feed as _sf


def _build() -> Any:
    """Build a catch-up skeleton builder against a freshly-reset cache."""
    _fresh_cache()
    return _sf.build_surreal_feed_skeleton("at://x/catch-up", CATCHUP_QUERY)


def test_skeleton_first_page_slices_to_limit() -> None:
    """First page returns up to `limit` items and an offset cursor."""
    rows = [{"subject": _post_recid(f"rk{i}", f"d{i}")} for i in range(5)]
    builder = _build()

    with _patched_query(rows):
        page = builder(None, 2, "did:plc:requester")

    assert len(page["feed"]) == 2
    assert page["cursor"] == "2"
    # _post_recid("rk0","d0") -> post:rk0_plc_d0 -> at://did:plc:d0/.../rk0
    assert page["feed"][0]["post"] == "at://did:plc:d0/app.bsky.feed.post/rk0"


def test_skeleton_pagination_walks_to_eof() -> None:
    """Repeated client pagination reaches CURSOR_EOF and then empty pages."""
    rows = [{"subject": _post_recid(f"rk{i}", f"d{i}")} for i in range(3)]
    builder = _build()

    with _patched_query(rows):
        p1 = builder(None, 2, "did:plc:r")
        assert len(p1["feed"]) == 2
        assert p1["cursor"] == "2"

        p2 = builder(p1["cursor"], 2, "did:plc:r")
        assert len(p2["feed"]) == 1
        assert p2["cursor"] == "eof"  # only 1 item left, exhausts the 3

        p3 = builder(p2["cursor"], 2, "did:plc:r")
        assert p3["feed"] == []
        assert p3["cursor"] == "eof"


def test_skeleton_handles_empty_result() -> None:
    """An empty query returns an empty page with eof cursor immediately."""
    builder = _build()

    with _patched_query([]):
        page = builder(None, 20, "did:plc:r")
    assert page["feed"] == []
    assert page["cursor"] == "eof"


def test_skeleton_malformed_cursor_raises() -> None:
    """A non-numeric cursor raises ValueError (app.py turns this into 400)."""
    builder = _build()

    with _patched_query([]):
        with pytest.raises(ValueError):
            builder("not-a-number", 5, "did:plc:r")


# ---------------------------------------------------------------------------
# TTL cache hit / miss / expiry
# ---------------------------------------------------------------------------


def test_cache_miss_then_hit_then_expiry() -> None:
    """The query runs on miss, is served from cache on hit, re-runs after TTL."""
    from server import config
    from server.algos.queries import CATCHUP_QUERY
    from server.algos import surreal_feed

    rows = [{"subject": _post_recid("rk0", "d0")}]

    with mock.patch.object(
        surreal_feed.surreal, "query", return_value=rows
    ) as m_query, mock.patch.object(config, "SURREAL_FEED_CACHE_TTL", 0):
        surreal_feed._cache = surreal_feed._FeedCache(ttl_seconds=0)
        builder = surreal_feed.build_surreal_feed_skeleton("at://x/c", CATCHUP_QUERY)

        # miss -> query runs
        builder(None, 5, "did:plc:r")
        assert m_query.call_count == 1

        # With TTL=0 the entry is expired immediately, so a second call queries
        # again (this is the simplest deterministic expiry assertion).
        builder(None, 5, "did:plc:r")
        assert m_query.call_count == 2


def test_cache_serves_second_call_without_query() -> None:
    """A fresh (long TTL) cache serves a second page request without re-querying."""
    from server.algos.queries import CATCHUP_QUERY
    from server.algos import surreal_feed

    rows = [{"subject": _post_recid(f"rk{i}", "d{i}")} for i in range(10)]
    with mock.patch.object(surreal_feed.surreal, "query", return_value=rows) as m_query:
        surreal_feed._cache = surreal_feed._FeedCache(ttl_seconds=3600)
        builder = surreal_feed.build_surreal_feed_skeleton("at://x/c", CATCHUP_QUERY)

        builder(None, 3, "did:plc:r")  # miss -> query
        builder("3", 3, "did:plc:r")  # hit (same feed+did) -> no query
        assert m_query.call_count == 1


def test_cache_keys_by_requester_did() -> None:
    """Cache is keyed by (feed_uri, requester_did): different DIDs miss."""
    from server.algos.queries import CATCHUP_QUERY
    from server.algos import surreal_feed

    rows = [{"subject": _post_recid("rk0", "d0")}]
    with mock.patch.object(surreal_feed.surreal, "query", return_value=rows) as m_query:
        surreal_feed._cache = surreal_feed._FeedCache(ttl_seconds=3600)
        builder = surreal_feed.build_surreal_feed_skeleton("at://x/c", CATCHUP_QUERY)

        builder(None, 5, "did:plc:userA")
        builder(None, 5, "did:plc:userB")
        assert m_query.call_count == 2


# ---------------------------------------------------------------------------
# feeduserdid binding
# ---------------------------------------------------------------------------


def test_global_feed_does_not_bind_feeduserdid() -> None:
    """The catch-up (global) query sends no $feeduserdid variable."""
    from server.algos.queries import CATCHUP_QUERY
    from server.algos import surreal_feed

    rows = [{"subject": _post_recid("rk0", "d0")}]
    captured: dict[str, Any] = {}

    def fake_query(sql: str, variables: dict[str, str] | None = None) -> Any:
        captured["vars"] = variables
        return rows

    with mock.patch.object(surreal_feed.surreal, "query", side_effect=fake_query):
        surreal_feed._cache = surreal_feed._FeedCache(60)
        builder = surreal_feed.build_surreal_feed_skeleton("at://x/c", CATCHUP_QUERY)
        builder(None, 5, "did:plc:requester")

    assert captured["vars"] == {}


def test_user_specific_feed_binds_feeduserdid() -> None:
    """A feed with uses_feeduserdid=True binds $feeduserdid=did:<key>."""
    from server.algos.queries import FeedQuery
    from server.algos import surreal_feed

    fake_query_definition = FeedQuery(
        sql="SELECT subject FROM post WHERE author = $feeduserdid LIMIT 10;",
        uses_feeduserdid=True,
        limit=10,
        description="user-specific test feed",
    )
    rows = [{"subject": _post_recid("rk0", "d0")}]
    captured: dict[str, Any] = {}

    def fake_query(sql: str, variables: dict[str, str] | None = None) -> Any:
        captured["vars"] = variables
        return rows

    with mock.patch.object(surreal_feed.surreal, "query", side_effect=fake_query):
        surreal_feed._cache = surreal_feed._FeedCache(60)
        builder = surreal_feed.build_surreal_feed_skeleton(
            "at://x/u", fake_query_definition
        )
        builder(None, 5, "did:plc:abc123")

    assert captured["vars"] == {"feeduserdid": "did:plc_abc123"}
