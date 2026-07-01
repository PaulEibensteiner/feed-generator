import importlib
import logging
import os
from collections import defaultdict
from types import SimpleNamespace

import pytest
import httpx
from atproto import Client, IdResolver, models

ORIG_CATCHUP_FEED_URI = (
    "at://did:plc:tenurhgjptubkk5zf5qhi3og/app.bsky.feed.generator/catch-up"
)

logger = logging.getLogger(__name__)


def resolve_feed_generator_endpoint(feed_uri: str) -> str:
    """Resolve a feed URI to its generator's https service endpoint.

    The feed URI is `at://<author-did>/app.bsky.feed.generator/<rkey>`. We fetch the
    generator record to get the generator's `did`, resolve that did's DID document,
    and return the `serviceEndpoint` for the `#bsky_fg` service.

    ATProto's AppView (api.bsky.app) does NOT proxy getFeedSkeleton -- it returns
    501 MethodNotImplemented. The generator must be called on its own endpoint.
    """
    # at://<repo>/app.bsky.feed.generator/<rkey>
    _, _, rest = feed_uri.partition("at://")
    repo_did, _, rkey = rest.partition("/app.bsky.feed.generator/")

    # com.atproto.repo.getRecord does not require auth, so no login needed.
    record = Client().com.atproto.repo.get_record(
        params={"repo": repo_did, "collection": "app.bsky.feed.generator", "rkey": rkey}
    )
    generator_did = record.value.did
    logger.info("feed generator did: %s", generator_did)

    did_doc = IdResolver().did.resolve(generator_did)
    services = {s.id: s.service_endpoint for s in did_doc.service}
    # service ids in the DID doc are typically relative, e.g. "#bsky_fg"
    fg_endpoint = services.get("#bsky_fg") or services.get(f"{generator_did}#bsky_fg")
    if not fg_endpoint:
        raise RuntimeError(f"no #bsky_fg service for {generator_did}: {services}")
    logger.info("service endpoint: %s", fg_endpoint)
    return fg_endpoint.rstrip("/")


def get_skeleton_raw(
    feed_uri: str, limit: int = 5, cursor: str | None = None
) -> tuple[list[str], str | None]:
    """Call getFeedSkeleton directly on the feed generator's own endpoint.

    Args:
        feed_uri: The at:// URI of the feed generator.
        limit: Maximum posts to request in this page.
        cursor: Opaque cursor from a previous page, or None for the first page.

    Returns:
        (post_uris, cursor). No auth: getFeedSkeleton on a generator is normally
        callable anonymously for public feeds.
    """
    endpoint = resolve_feed_generator_endpoint(feed_uri)
    url = f"{endpoint}/xrpc/app.bsky.feed.getFeedSkeleton"
    request_params: dict[str, str | int] = {"feed": feed_uri, "limit": limit}
    if cursor is not None:
        request_params["cursor"] = cursor
    resp = httpx.get(url, params=request_params, timeout=30)
    resp.raise_for_status()
    body = resp.json()
    post_uris = [item["post"] for item in body.get("feed", [])]
    return post_uris, body.get("cursor")


@pytest.fixture()
def isolated_feed_environment(monkeypatch, tmp_path):
    db_path = tmp_path / "feed_test.sqlite3"
    monkeypatch.setenv("FEED_DATABASE_PATH", str(db_path))
    monkeypatch.setenv("HOSTNAME", "localhost")
    monkeypatch.setenv("FEED_URI", "at://did:example:feed")

    import server.database as database_module
    import server.data_filter as data_filter_module
    import server.algos.feed as feed_module

    importlib.reload(database_module)
    importlib.reload(data_filter_module)
    importlib.reload(feed_module)

    database_module.db.connect(reuse_if_open=True)
    database_module.db.create_tables(
        [database_module.Post, database_module.SubscriptionState], safe=True
    )

    yield database_module, data_filter_module, feed_module

    database_module.db.close()


def make_created_post(uri, cid, text, created_at="2024-01-01T00:00:00Z"):
    return {
        "uri": uri,
        "cid": cid,
        "author": {"did": "did:example:123"},
        "record": SimpleNamespace(
            text=text,
            created_at=created_at,
            embed=None,
            reply=None,
        ),
    }


def test_feed_handler_builds_from_local_operations(isolated_feed_environment):
    database_module, data_filter_module, feed_module = isolated_feed_environment

    ops = defaultdict(lambda: {"created": [], "deleted": []})
    ops[models.ids.AppBskyFeedPost]["created"].extend(
        [
            make_created_post("at://post/1", "cid-1", "Python is great"),
            make_created_post("at://post/2", "cid-2", "No match here"),
            make_created_post("at://post/3", "cid-3", "Python again"),
        ]
    )

    data_filter_module.operations_callback(ops)

    result = feed_module.handler(None, 10)
    uris = [item["post"] for item in result["feed"]]

    assert uris == ["at://post/3", "at://post/1"]
    assert result["cursor"].endswith("cid-1")


def test_feed_handler_supports_cursor_pagination(isolated_feed_environment):
    database_module, data_filter_module, feed_module = isolated_feed_environment

    ops = defaultdict(lambda: {"created": [], "deleted": []})
    ops[models.ids.AppBskyFeedPost]["created"].extend(
        [
            make_created_post("at://post/1", "cid-1", "Python one"),
            make_created_post("at://post/2", "cid-2", "Python two"),
            make_created_post("at://post/3", "cid-3", "Python three"),
        ]
    )

    data_filter_module.operations_callback(ops)

    first_page = feed_module.handler(None, 2)
    assert [item["post"] for item in first_page["feed"]] == [
        "at://post/3",
        "at://post/2",
    ]

    second_page = feed_module.handler(first_page["cursor"], 2)
    assert [item["post"] for item in second_page["feed"]] == ["at://post/1"]


def _collect_all_posts(feed_uri: str, max_pages: int = 20) -> list[str]:
    """Page through getFeedSkeleton for a generator until exhausted or max_pages."""
    posts: list[str] = []
    cursor: str | None = None
    for _ in range(max_pages):
        # getFeedSkeleton uses a cursor in the next page request, so we page until
        # the generator stops returning one.
        page_posts, cursor = get_skeleton_raw(feed_uri, limit=100, cursor=cursor)
        posts.extend(page_posts)
        if not cursor:
            break
    return posts


@pytest.mark.skipif(
    not os.environ.get("MINE_FEED_URI"),
    reason="Set MINE_FEED_URI to the user's published catch-up feed at:// URI",
)
def test_my_catchup_matches_skyfeed_catchup():
    """Compare my catch-up feed skeleton against skyfeed.xyz's.

    Feeds index the same network with slight lag, so exact equality is unrealistic.
    Assertions kept intentionally minimal per the task definition:
        1. my skeleton is non-empty
        2. >=90% of the posts in the skyfeed skeleton are also in my skeleton
    """
    mine_uri = os.environ["MINE_FEED_URI"]

    mine_posts = _collect_all_posts(mine_uri)
    skyfeed_posts = _collect_all_posts(ORIG_CATCHUP_FEED_URI)

    # 1. non-empty
    assert mine_posts, "my catch-up feed returned no posts"

    # 2. >=90% overlap
    mine_set = set(mine_posts)
    matched = sum(1 for uri in skyfeed_posts if uri in mine_set)
    overlap = matched / len(skyfeed_posts) if skyfeed_posts else 1.0
    assert overlap >= 0.9, (
        f"only {matched}/{len(skyfeed_posts)} skyfeed posts present in my feed "
        f"({overlap:.1%} < 90%)"
    )
