import sys
import signal
import threading

from server import config
from server import data_stream
from server.logger import logger

from flask import Flask, jsonify, request

from server.algos import algos, surreal_algos
from server.data_filter import operations_callback
from server.auth import AuthorizationError, validate_auth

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


@app.route("/xrpc/app.bsky.feed.getFeedSkeleton", methods=["GET"])
def get_feed_skeleton():
    try:
        requester_did = validate_auth(request)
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
        except ValueError:
            return "Malformed cursor", 400
        return jsonify(body)

    algo = algos.get(feed) if feed is not None else None
    if algo is None:
        return "Unsupported algorithm", 400

    try:
        cursor = request.args.get("cursor", default=None, type=str)
        limit = request.args.get("limit", default=20, type=int)
        body = algo(cursor, limit)
    except ValueError:
        return "Malformed cursor", 400

    return jsonify(body)
