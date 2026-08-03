import sys
import signal
import threading

from server import config
from server import data_stream
from server.logger import logger

from flask import Flask, jsonify, request
from pydantic import ValidationError

from server.algos import (
    algos,
    queries as feed_queries,
    settings as feed_settings,
    surreal_algos,
)
from server.algos.queries import AdditiveWeightedVariables
from server.data_filter import operations_callback
from server.auth import AuthorizationError, NotAllowlistedError, validate_auth
from server.surreal import warm_connection

app = Flask(__name__)

stream_stop_event = threading.Event()
stream_thread = threading.Thread(
    target=data_stream.run,
    args=(
        config.SERVICE_DID,
        operations_callback,
        stream_stop_event,
    ),
)
stream_thread.start()

# Eagerly open the SurrealDB singleton so the first feed request doesn't pay
# the WS handshake cost AND so a permanently-wedged DB (Stale connection
# object) gets noticed/recovered at boot rather than surfacing as a 500 on
# the first feed view. Best-effort: if the DB happens to be down at boot the
# first request will retry via get_db().
if config.SURREAL_FEEDS:
    warm_connection()


def sigint_handler(*_):
    print("Stopping data stream...")
    stream_stop_event.set()
    sys.exit(0)


signal.signal(signal.SIGINT, sigint_handler)


@app.route("/")
def index():
    return (
        "ATProto Feed Generator powered by The AT Protocol SDK for Python"
        " (https://github.com/MarshalX/atproto)."
    )


@app.route("/.well-known/did.json", methods=["GET"])
def did_json():
    if not config.SERVICE_DID or not config.HOSTNAME:
        return "", 404
    if not config.SERVICE_DID.endswith(config.HOSTNAME):
        return "", 404

    return jsonify(
        {
            "@context": ["https://www.w3.org/ns/did/v1"],
            "id": config.SERVICE_DID,
            "service": [
                {
                    "id": "#bsky_fg",
                    "type": "BskyFeedGenerator",
                    "serviceEndpoint": f"https://{config.HOSTNAME}",
                }
            ],
        }
    )


if config.SQLITE_FEED_URI or surreal_algos:

    @app.route("/xrpc/app.bsky.feed.describeFeedGenerator", methods=["GET"])
    def describe_feed_generator():
        feeds = [{"uri": uri} for uri in [*algos.keys(), *surreal_algos.keys()]]
        response = {
            "encoding": "application/json",
            "body": {"did": config.SERVICE_DID, "feeds": feeds},
        }
        return jsonify(response)

else:
    logger.warning(
        "No feeds configured (SQLITE_FEED_URI unset and no surreal feeds); "
        "the describeFeedGenerator endpoint is disabled."
    )


@app.route("/api/feed-settings/<rkey>", methods=["GET", "POST"])
def feed_settings_endpoint(rkey):
    """Read or update the authenticated requester's per-feed AWR settings.

    GET returns the requester's currently stored (or default)
    :class:`AdditiveWeightedVariables`. POST merges a partial JSON body of
    field overrides over the current settings, validates, persists, and
    returns the resulting settings. Only feeds whose ``variables`` model is
    :class:`AdditiveWeightedVariables` (currently ``additive-weighted``)
    support this; other feed rkeys are rejected with 400.
    """
    try:
        requester_did = validate_auth(request)
    except NotAllowlistedError:
        return "Forbidden", 403
    except AuthorizationError:
        return "Unauthorized", 401

    feed_query_cls = feed_queries.QUERIES.get(rkey)
    if feed_query_cls is None:
        return jsonify({"error": "Unknown feed"}), 404

    variables_type = feed_query_cls.model_fields["variables"].annotation
    if variables_type is not AdditiveWeightedVariables:
        return jsonify({"error": "This feed has no configurable settings"}), 400

    if not config.SURREAL_FEED_AUTHOR_DID:
        return jsonify({"error": "Surreal feeds are not configured"}), 500
    feed_uri = f"at://{config.SURREAL_FEED_AUTHOR_DID}/app.bsky.feed.generator/{rkey}"

    if request.method == "GET":
        current = feed_settings.get_additive_weighted_variables(feed_uri, requester_did)
        return jsonify(current.model_dump(mode="json"))

    body = request.get_json(silent=True)
    if not isinstance(body, dict):
        return jsonify({"error": "Request body must be a JSON object"}), 400

    try:
        updated = feed_settings.set_additive_weighted_variables(
            feed_uri, requester_did, body
        )
    except ValidationError as exc:
        return jsonify({"error": "Invalid settings", "details": exc.errors()}), 400

    return jsonify(updated.model_dump(mode="json"))


@app.route("/xrpc/app.bsky.feed.getFeedSkeleton", methods=["GET"])
def get_feed_skeleton():
    try:
        requester_did = validate_auth(request)
    except NotAllowlistedError:
        return "Forbidden", 403
    except AuthorizationError:
        return "Unauthorized", 401

    feed = request.args.get("feed", default=None, type=str)

    # SurrealDB-backed feeds take the extended (cursor, limit, requester_did)
    # signature; legacy SQLite algos take (cursor, limit).
    surreal_algo = surreal_algos.get(feed) if feed is not None else None
    if surreal_algo is not None:
        try:
            cursor = request.args.get("cursor", default=None, type=str)
            limit = request.args.get("limit", default=20, type=int)
            body = surreal_algo(cursor, limit, requester_did)
        except ValueError as exc:
            logger.warning("Feed request rejected: %s", exc)
            return "Malformed cursor", 400
        return jsonify(body)

    algo = algos.get(feed) if feed is not None else None
    if algo is None:
        return "Unsupported algorithm", 400

    try:
        cursor = request.args.get("cursor", default=None, type=str)
        limit = request.args.get("limit", default=20, type=int)
        body = algo(cursor, limit)
    except ValueError as exc:
        logger.warning("Feed request rejected: %s", exc)
        return "Malformed cursor", 400

    return jsonify(body)
