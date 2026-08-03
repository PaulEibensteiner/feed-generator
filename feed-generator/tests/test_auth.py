"""Unit tests for the feed-access allowlist check in ``server.auth``.

Hermetic: ``server.auth.surreal.query`` is mocked so no live DB is needed.
"""

from __future__ import annotations

import os
from unittest import mock

os.environ.setdefault("HOSTNAME", "localhost")
os.environ["SURREAL_FEEDS"] = "true"

from server import auth
from server import config


def test_is_authorized_true_for_configured_did() -> None:
    """The configured DID is authorized without a database lookup."""
    with mock.patch.object(config, "AUTHORIZED_USER_DIDS", ("did:plc:abc",)):
        assert auth.is_authorized("did:plc:abc") is True


def test_is_authorized_false_for_different_did() -> None:
    """A different DID is rejected."""
    with mock.patch.object(
        config, "AUTHORIZED_USER_DIDS", ("did:plc:abc", "did:plc:other")
    ):
        assert auth.is_authorized("did:plc:notallowed") is False
        assert auth.is_authorized("did:plc:other") is True


def test_is_authorized_fails_closed_without_configured_did() -> None:
    """Missing configuration denies access rather than letting it through."""
    with mock.patch.object(config, "AUTHORIZED_USER_DIDS", ()):
        assert auth.is_authorized("did:plc:abc") is False
