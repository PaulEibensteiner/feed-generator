import importlib
import os
from collections import defaultdict
from types import SimpleNamespace

import pytest
from atproto import models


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
