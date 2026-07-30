"""Unit tests for the feed-access allowlist check in ``server.auth``.

Hermetic: ``server.auth.surreal.query`` is mocked so no live DB is needed.
"""

from __future__ import annotations

import os
from unittest import mock

os.environ.setdefault("HOSTNAME", "localhost")
os.environ["SURREAL_FEEDS"] = "true"

from server import auth


def test_is_authorized_true_when_row_exists() -> None:
    """A non-empty query result means the DID is allowlisted."""
    with mock.patch.object(
        auth.surreal, "query", return_value=[{"did": "did:plc_abc"}]
    ):
        assert auth.is_authorized("did:plc:abc") is True


def test_is_authorized_false_when_no_row() -> None:
    """An empty query result means the DID is not allowlisted."""
    with mock.patch.object(auth.surreal, "query", return_value=[]):
        assert auth.is_authorized("did:plc:notallowed") is False


def test_is_authorized_fails_closed_on_db_error() -> None:
    """A DB/query error denies access rather than letting the request through."""
    with mock.patch.object(auth.surreal, "query", side_effect=RuntimeError("boom")):
        assert auth.is_authorized("did:plc:abc") is False
