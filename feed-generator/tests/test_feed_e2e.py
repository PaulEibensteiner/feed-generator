import importlib
import logging
import os
from collections import defaultdict
from types import SimpleNamespace

import pytest
import httpx
from atproto import Client, IdResolver, models

logger = logging.getLogger(__name__)

TEST_TIMEOUT = 60


def resolve_feed_generator_endpoint(feed_uri: str) -> str:
    """Resolve a feed URI to its generator's https service endpoint.

    The feed URI is `at://<author-did>/app.bsky.feed.generator/<rkey>`. We fetch the
    generator record to get the generator's `did`, resolve that did's DID document,
    and return the `serviceEndpoint` for the `#bsky_fg` service.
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


def get_hydrated_feed(
    feed_uri: str, limit: int = 5, cursor: str | None = None
) -> tuple[list[str], str | None]:
    """Get fully hydrated feed data via AppView.

    Uses AppView's getFeed which returns fully hydrated feed data with embedded
    posts, authors, and rich media. This works for public feeds without requiring
    direct access to feed generators or Service JWTs.

    Args:
        feed_uri: The at:// URI of the feed generator.
        limit: Maximum posts to request in this page.
        cursor: Opaque cursor from a previous page, or None for the first page.

    Returns:
        (post_uris, cursor). Post URIs can be used to compare feeds across
        different implementations.
    """
    # Strip any quotes that might be present in environment variables
    feed_uri = feed_uri.strip('"').strip("'")

    # Use the AppView (api.bsky.app) which supports getFeed for public feeds
    appview_client = Client()
    appview_client.login(
        os.environ["HANDLE"],
        os.environ["PASSWORD"],
    )
    request_params: dict[str, str | int] = {"feed": feed_uri, "limit": limit}
    if cursor is not None:
        request_params["cursor"] = cursor

    logger.info("Requesting hydrated feed from AppView: %s", feed_uri)
    response = appview_client.app.bsky.feed.get_feed(params=request_params, timeout=60)

    # Extract post URIs from the hydrated feed data
    post_uris = [item.post.uri for item in response.feed if item.post]
    cursor = response.cursor

    logger.info(
        "Got %d hydrated posts from AppView, cursor: %s", len(post_uris), cursor
    )
    return post_uris, cursor


@pytest.mark.skipif(
    not os.environ.get("HANDLE") or not os.environ.get("PASSWORD"),
    reason="HANDLE and PASSWORD environment variables must be set to run this test",
)
@pytest.mark.parametrize(
    "feed_uri",
    [
        "at://did:plc:36nrsbevcakyy3hdyrlxg6sg/app.bsky.feed.generator/python",
        "at://did:plc:36nrsbevcakyy3hdyrlxg6sg/app.bsky.feed.generator/catch-up",
        "at://did:plc:36nrsbevcakyy3hdyrlxg6sg/app.bsky.feed.generator/additive-weighted",
    ],
)
def test_get_hydrated_feed(feed_uri):
    """Test that we can retrieve a hydrated feed from a generator.

    Note: This test requires the feed to be accessible via AppView's getFeed.
    Requires HANDLE and PASSWORD to be set in environment.
    Also requires the Flask server to be running so AppView can call back to fetch the feed skeleton.
    """
    post_uris, cursor = get_hydrated_feed(feed_uri)
    # assert len(post_uris) > 0, "hydrated feed returned no posts"
    # Cursor may be None if there are fewer posts than the limit
    assert cursor is None or isinstance(
        cursor, str
    ), "cursor should be a string or None"


@pytest.fixture()
def isolated_feed_environment(monkeypatch, tmp_path):
    db_path = tmp_path / "feed_test.sqlite3"
    monkeypatch.setenv("FEED_DATABASE_PATH", str(db_path))
    monkeypatch.setenv("HOSTNAME", "localhost")
    monkeypatch.setenv("SQLITE_FEED_URI", "at://did:example:feed")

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

    result = feed_module.build_sqlite_feed_skeleton(None, 10)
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

    first_page = feed_module.build_sqlite_feed_skeleton(None, 2)
    assert [item["post"] for item in first_page["feed"]] == [
        "at://post/3",
        "at://post/2",
    ]

    second_page = feed_module.build_sqlite_feed_skeleton(first_page["cursor"], 2)
    assert [item["post"] for item in second_page["feed"]] == ["at://post/1"]


def _collect_all_posts(feed_uri: str, max_pages: int = 20) -> list[str]:
    """Page through and hydrate a generator feed until exhausted or max_pages.

    Gets feed skeletons from the generator server and hydrates post data from
    the AppView. We extract just the post URIs for comparison purposes.

    Args:
        feed_uri: The at:// URI of the feed generator.
        max_pages: Maximum number of pages to fetch (prevents infinite loops).

    Returns:
        List of post URIs from all pages.
    """
    posts: list[str] = []
    cursor: str | None = None
    for page_num in range(max_pages):
        logger.info("Fetching page %d for feed %s", page_num + 1, feed_uri)
        # get_hydrated_feed uses a cursor in the next page request
        page_posts, cursor = get_hydrated_feed(feed_uri, limit=100, cursor=cursor)
        posts.extend(page_posts)
        if not cursor:
            logger.info("No more pages available after %d pages", page_num + 1)
            break
    return posts


@pytest.mark.skipif(
    not os.environ.get("MY_TEST_FEED_URI")
    or not os.environ.get("ORIGINAL_TEST_FEED_URI"),
    reason=(
        "MY_TEST_FEED_URI and ORIGINAL_TEST_FEED_URI must be set in the environment to"
        " run this test"
    ),
)
def test_my_feed_matches_original():
    """Compare my feed against an original reference feed.

    Uses hydrated full feed data retrieved via the AppView, which provides
    complete post objects with authors and embedded content. We extract just
    the post URIs for comparison purposes.

    Feeds index the same network with slight lag, so exact equality is unrealistic.
    Assertions kept intentionally minimal per the task definition:
        1. my feed is non-empty
        2. >=90% of the posts in the original feed are also in my feed
    """
    mine_uri = os.environ["MY_TEST_FEED_URI"].strip('"').strip("'")
    original_feed_uri = os.environ["ORIGINAL_TEST_FEED_URI"].strip('"').strip("'")

    mine_posts = _collect_all_posts(mine_uri)
    original_posts = _collect_all_posts(original_feed_uri)

    # 1. non-empty
    assert mine_posts, "my feed returned no posts"

    # 2. >=90% overlap
    mine_set = set(mine_posts)
    matched = sum(1 for uri in original_posts if uri in mine_set)
    overlap = matched / len(original_posts) if original_posts else 1.0
    assert overlap >= 0.9, (
        f"only {matched}/{len(original_posts)} original feed posts present in my feed "
        f"({overlap:.1%} < 90%)"
    )
