"""SurrealDB client, DID-key encoding, and record-id <-> AT URI conversion.

This module wraps the official ``surrealdb`` PyPI client (v2.x blocking API) and
provides the helpers the SurrealQL-backed feed algos need:

* :func:`get_db`  -- lazily-signed-in singleton connection (NS/DB from config).
* :func:`query`   -- one-line helper that logs failures and returns the result.
* :func:`did_to_key` / :func:`key_to_did` -- DID <-> indexer record-id key form.
* :func:`record_id_to_at_uri` -- inverse of ``indexer/utils.rs::at_uri_to_record_id``.

All functions bail (log + raise) when Surreal is disabled in config so the legacy
SQLite-only path keeps working. See ``docs/surreal_schema.md`` for the schema and
query contract.
"""

from __future__ import annotations

import threading
from typing import Any, Optional, Protocol, Union, runtime_checkable

import surrealdb
from surrealdb.errors import parse_query_error

from server import config
from server.logger import logger

# @runtime_checkable
# class SurrealConnection(Protocol):
#     """Structural type for the subset of the surrealdb blocking client we use.

#     The official ``surrealdb`` package exposes ``Surreal(url)`` as a factory
#     whose return type is a union of connection classes with no shared base, so
#     we type against this Protocol instead (composition, not inheritance).
#     """

#     def signin(self, vars: dict[str, Any]) -> Any: ...

#     def use(self, namespace: str, database: str) -> Any: ...

#     def query_raw(self, sql: str, vars: Optional[dict[str, Any]] = None) -> Any: ...


# The union the factory actually returns; used only to annotate the harness.
SurrealConnectionType = Union[
    "surrealdb.BlockingEmbeddedSurrealConnection",
    "surrealdb.BlockingWsSurrealConnection",
    "surrealdb.BlockingHttpSurrealConnection",
]

# The one and only signed-in connection (created lazily on first use). The WS
# blocking client is thread-safe for concurrent ``query`` calls within a single
# process; we guard construction with a lock so two threads never race to open
# two sockets.
_db_lock = threading.Lock()
_db: Optional[SurrealConnectionType] = None


def get_db() -> SurrealConnectionType:
    """Return the lazily-created, signed-in SurrealDB singleton connection.

    Logs and raises :class:`RuntimeError` if Surreal feeds are disabled in config
    (keeps callers explicit about the failure mode rather than silently no-op'ing).
    """
    global _db
    if not config.SURREAL_FEEDS:
        raise RuntimeError(
            "SurrealDB feeds are disabled (SURREAL_FEEDS is falsy); "
            "the surreal client must not be used in this mode."
        )
    if _db is None:
        with _db_lock:
            if _db is None:  # double-checked locking
                logger.info(
                    "Connecting to SurrealDB at %s (ns=%s db=%s)",
                    config.SURREAL_URL,
                    config.SURREAL_NS,
                    config.SURREAL_DB,
                )
                db = surrealdb.Surreal(config.SURREAL_URL)
                db.signin(
                    {"username": config.SURREAL_USER, "password": config.SURREAL_PASS}
                )
                db.use(config.SURREAL_NS, config.SURREAL_DB)
                _db = db  # type: ignore[assignment] - factory union matches the Protocol structurally
    assert _db is not None
    return _db


def query(sql: str, vars: Optional[dict[str, Any]] = None) -> Any:
    """Run a SurrealQL statement and return its result, logging on failure.

    Args:
        sql: A single SurrealQL statement (multi-statement scripts return only the
            final statement's result with the blocking client; prefer a single
            statement so the return value is unambiguous).
        vars: Optional bind variables for ``$name`` placeholders in ``sql``.

    Returns:
        The query result (typically a list of row dicts); ``None`` if no rows.

    Raises:
        :class:`RuntimeError`: If Surreal feeds are disabled or the query errors.
    """
    db = get_db()
    try:
        response = db.query_raw(sql, vars or {})
        db.check_response_for_error(response, "query")
        db.check_response_for_result(response, "query")
        result = response["result"][-1]
        if result.get("status") == "ERR":
            raise parse_query_error(result)
        return result["result"]
    except Exception as exc:  # noqa: BLE001 - log + re-raise as RuntimeError
        logger.exception("SurrealQL query failed: %s", sql)
        raise RuntimeError(f"SurrealQL query failed: {exc}") from exc


def did_to_key(did: str) -> str:
    """Convert a canonical DID to the indexer's record-id key form.

    Mirrors ``indexer/src/database/utils.rs::did_to_key`` (ported from skyfeed
    ``surrealdb.dart::didToKey``):

        did:plc:<hex>             -> plc_<hex>
        did:web:<host.with.dots>  -> web_<host_with_underscores>

    For ``did:web`` the host part has dots replaced by ``_`` and hyphens by
    ``__`` so the key is a safe RecordID key.

    Args:
        did: The canonical DID, e.g. ``did:plc:abc`` or ``did:web:foo.example``.

    Returns:
        The indexer record-id key form, e.g. ``plc_abc``.
    """
    if did.startswith("did:plc:"):
        return f"plc_{did[8:]}"
    if did.startswith("did:web:"):
        host = did[8:]
        return "web_" + host.replace(".", "_").replace("-", "__")
    raise ValueError(f"Unsupported DID format (expected did:plc/did:web): {did}")


def key_to_did(key: str) -> str:
    """Convert an indexer record-id key back to a canonical DID.

    Inverse of :func:`did_to_key`. Matches
    ``indexer/src/database/utils.rs::unsafe_user_key_to_did``: ``__`` -> ``-``,
    ``_`` -> ``.``. Order matters: hyphens must be restored *before* the plc/web
    separator split because a ``did:web`` host can legitimately contain a dot.

    Args:
        key: The indexer key form, e.g. ``plc_abc`` or ``web_foo_example``.

    Returns:
        The canonical DID, e.g. ``did:plc:abc``.
    """
    if key.startswith("plc_"):
        return f"did:plc:{key[4:]}"
    if key.startswith("web_"):
        # did:web hosts: restore double-underscore -> hyphen FIRST, then
        # remaining single underscores -> dots. (A web host can have dots but
        # not underscores, so single-_ is unambiguously a dot.)
        host = key[4:].replace("__", "-").replace("_", ".")
        return f"did:web:{host}"
    raise ValueError(f"Unsupported key format (expected plc_/web_): {key}")


def did_to_full_key(did: str) -> str:
    """Return the ``did:<key>`` form stored in some record fields (e.g. post.author).

    The indexer's ``did_to_key_impl(.., full=true)`` produces ``did:plc_<hex>``
    which is how the ``author`` field on ``post`` records is stored. This is a
    convenience wrapper for querying those fields directly.

    Args:
        did: The canonical DID.

    Returns:
        The full key form, e.g. ``did:plc_abc``.
    """
    return f"did:{did_to_key(did)}"


def record_id_to_at_uri(record_id: str) -> str:
    """Convert a SurrealDB post record-id back to its AT URI.

    Inverse of ``indexer/src/database/utils.rs::at_uri_to_record_id``. The
    indexer keys posts as ``<rkey>_<didkey>`` where ``didkey`` is ``plc_<hex>``
    or ``web_<...>``. This splits off the trailing key, decodes it to a DID, and
    rebuilds ``at://<did>/app.bsky.feed.post/<rkey>``.

    Args:
        record_id: The record id string as returned by SurrealDB, e.g.
            ``post:3k2usiflqtd22_plc_xav3zyko74nb5mwr4cng6ngo``.

    Returns:
        The reconstructed AT URI.

    Raises:
        :class:`ValueError`: If the record id is not a post record or is
            malformed.
    """
    table_sep = record_id.find(":")
    if table_sep < 0:
        raise ValueError(f"Not a record id (missing table separator): {record_id}")
    table = record_id[:table_sep]
    key = record_id[table_sep + 1 :]
    if table != "post":
        raise ValueError(
            f"record_id_to_at_uri only handles post records, got table={table!r}"
        )

    # Split <rkey>_<didkey> on the LAST _plc_ / _web_ boundary. We search for the
    # didkey marker; didkey is always plc_<hex> or web_<encoded> with no further
    # underscores inside plc_ and only encoded ones inside web_.
    plc_idx = key.rfind("_plc_")
    web_idx = key.rfind("_web_")
    sep_idx = max(plc_idx, web_idx)
    if sep_idx < 0:
        raise ValueError(f"Could not find didkey separator in record id: {record_id}")
    # sep_idx points at the leading '_' of '_plc_'/'_web_'.
    rkey = key[:sep_idx]
    didkey = key[sep_idx + 1 :]  # e.g. "plc_xav3..." or "web_foo_example"
    did = key_to_did(didkey)
    return f"at://{did}/app.bsky.feed.post/{rkey}"
