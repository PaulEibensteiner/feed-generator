"""End-to-end tests for the Flask server's HTTP routes.

Exercises the real routing/validation/persistence path (Flask test client ->
``server.app`` -> ``server.algos.settings`` -> SurrealDB) rather than calling
internal functions directly. Auth is stubbed since JWT verification requires
resolving a real DID document over the network.

The feed-settings tests talk to a real local SurrealDB instance in the
isolated ``atp_test`` namespace/database (same convention as
tests/test_additive_retrieval.py) and are skipped if none is reachable.
"""

from __future__ import annotations

import os
import socket
from unittest import mock

import pytest
import surrealdb

os.environ.setdefault("HOSTNAME", "localhost")
os.environ["SURREAL_FEEDS"] = "true"

TEST_URL = os.environ.get("SURREAL_TEST_URL", "ws://127.0.0.1:8000/rpc")
TEST_NS = "atp_test"
TEST_DB = "atp_test"
AUTHOR_DID = "did:plc:e2etestauthor"
REQUESTER_DID = "did:plc:e2etestrequester"
# Never seeded into authorized_user; used to test the allowlist denies it.
UNAUTHORIZED_DID = "did:plc:e2etestunauthorized"
FEED_URI = f"at://{AUTHOR_DID}/app.bsky.feed.generator/additive-weighted"

SCHEMA_SQL = """
DEFINE TABLE did SCHEMALESS;
DEFINE TABLE authorized_user SCHEMAFULL;
DEFINE FIELD did ON TABLE authorized_user TYPE record<did>;
DEFINE FIELD addedAt ON TABLE authorized_user TYPE datetime DEFAULT time::now();
DEFINE TABLE awr_settings SCHEMAFULL;
DEFINE FIELD user ON TABLE awr_settings TYPE record<did>;
DEFINE FIELD feed_uri ON TABLE awr_settings TYPE string;
DEFINE FIELD content_based_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD collaborative_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD following_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD inverse_posting_weight ON TABLE awr_settings TYPE float DEFAULT 0.1;
DEFINE FIELD recency_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD popularity_weight ON TABLE awr_settings TYPE float DEFAULT 0.1;
DEFINE FIELD min_content_based_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD min_collaborative_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD min_following_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD min_inverse_posting_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD max_age ON TABLE awr_settings TYPE duration DEFAULT 24h;
DEFINE FIELD min_likes ON TABLE awr_settings TYPE int DEFAULT 0;
DEFINE FIELD updatedAt ON TABLE awr_settings TYPE datetime VALUE time::now();
"""


def _port_reachable(url: str, timeout: float = 1.0) -> bool:
    """Best-effort reachability check for a SurrealDB WS or HTTP URL."""
    from urllib.parse import urlparse

    parsed = urlparse(url)
    try:
        with socket.create_connection(
            (parsed.hostname or "127.0.0.1", parsed.port or 8000), timeout=timeout
        ):
            return True
    except OSError:
        return False


@pytest.fixture()
def surreal_test_db(monkeypatch):
    """Point the app at a freshly (re)created `atp_test` namespace/database."""
    if not _port_reachable(TEST_URL):
        pytest.skip(f"SurrealDB test endpoint {TEST_URL} is not reachable")

    from server import config, surreal

    monkeypatch.setattr(config, "SURREAL_NS", TEST_NS)
    monkeypatch.setattr(config, "SURREAL_DB", TEST_DB)
    monkeypatch.setattr(config, "SURREAL_FEED_AUTHOR_DID", AUTHOR_DID)
    monkeypatch.setattr(config, "SURREAL_FEEDS", True)
    surreal._db = None  # drop any cached connection so it targets the test db

    setup_db = surrealdb.Surreal(TEST_URL)
    setup_db.signin({"username": config.SURREAL_USER, "password": config.SURREAL_PASS})
    setup_db.use(TEST_NS, TEST_DB)
    setup_db.query(f"REMOVE DATABASE IF EXISTS {TEST_DB};")
    setup_db.query(f"DEFINE DATABASE {TEST_DB};")
    setup_db.use(TEST_NS, TEST_DB)
    setup_db.query(SCHEMA_SQL)
    setup_db.query(
        "UPSERT type::record('authorized_user', $key) SET did = <record>$user;",
        {
            "key": surreal.did_to_key(REQUESTER_DID),
            "user": surreal.did_to_full_key(REQUESTER_DID),
        },
    )

    yield

    surreal._db = None


@pytest.fixture()
def client():
    """Flask test client with auth stubbed to always succeed as REQUESTER_DID."""
    from server.app import app

    with mock.patch("server.app.validate_auth", return_value=REQUESTER_DID):
        yield app.test_client()


@pytest.fixture()
def real_auth_client():
    """Client factory that runs the real validate_auth (allowlist included).

    Only JWT signature decoding is stubbed (it needs a live DID document to
    verify against); the allowlist check itself hits the real SurrealDB.
    """
    from types import SimpleNamespace

    from server.app import app

    with mock.patch("server.auth.verify_jwt") as mocked_verify:

        def _client_for(did: str):
            mocked_verify.return_value = SimpleNamespace(iss=did)
            return app.test_client()

        yield _client_for


def test_get_feed_skeleton_requires_auth():
    """Requests without a valid Authorization header are rejected with 401."""
    from server.app import app

    resp = app.test_client().get(
        "/xrpc/app.bsky.feed.getFeedSkeleton?feed=at://x/app.bsky.feed.generator/y"
    )
    assert resp.status_code == 401


def test_feed_settings_unknown_feed_returns_404(client):
    """An rkey not present in the feed registry is rejected with 404."""
    resp = client.get("/api/feed-settings/does-not-exist")
    assert resp.status_code == 404


def test_feed_settings_rejects_non_configurable_feed(client):
    """A feed without AdditiveWeightedVariables (catch-up) is rejected with 400."""
    resp = client.get("/api/feed-settings/catch-up")
    assert resp.status_code == 400


def test_feed_settings_roundtrip(client, surreal_test_db):
    """GET returns defaults, POST persists a partial update, GET reflects it."""
    get_resp = client.get("/api/feed-settings/additive-weighted")
    assert get_resp.status_code == 200
    assert get_resp.get_json()["min_likes"] == 0

    post_resp = client.post(
        "/api/feed-settings/additive-weighted",
        json={"min_likes": 7, "max_age": "48h"},
    )
    assert post_resp.status_code == 200
    body = post_resp.get_json()
    assert body["min_likes"] == 7
    assert body["max_age"] == "2d"
    # Untouched fields keep their default rather than resetting.
    assert body["content_based_weight"] == 0.2

    get_resp_2 = client.get("/api/feed-settings/additive-weighted")
    assert get_resp_2.get_json()["min_likes"] == 7


def test_feed_settings_rejects_invalid_value(client, surreal_test_db):
    """A value that fails AdditiveWeightedVariables validation returns 400."""
    resp = client.post(
        "/api/feed-settings/additive-weighted", json={"min_likes": "not-a-number"}
    )
    assert resp.status_code == 400


@pytest.mark.parametrize(
    "did,expected_status",
    [
        (REQUESTER_DID, 200),  # seeded into authorized_user by surreal_test_db
        (UNAUTHORIZED_DID, 403),  # never added to authorized_user
    ],
)
def test_feed_settings_enforces_allowlist(
    real_auth_client, surreal_test_db, did, expected_status
):
    """Only allowlisted DIDs may read/update feed settings; others get 403."""
    client = real_auth_client(did)
    resp = client.get(
        "/api/feed-settings/additive-weighted",
        headers={"Authorization": "Bearer faketoken"},
    )
    assert resp.status_code == expected_status
