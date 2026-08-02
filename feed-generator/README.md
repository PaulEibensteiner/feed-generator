# ATProto Feed Generator powered by [The AT Protocol SDK for Python](https://github.com/MarshalX/atproto)

> Feed Generators are services that provide custom algorithms to users through the AT Protocol.

Official overview (read it first): https://github.com/bluesky-social/feed-generator#overview

## Getting Started

We've set up this simple server with SQLite to store and query data. Feel free to switch this out for whichever database you prefer.

Next, you will need to do two things:

1. Implement filtering logic in `server/data_filter.py`.
2. Copy `.env.example` to `.env`
3. Optionally implement custom feed generation logic in `server/algos`.

We've taken care of setting this server up with a did:web. However, you're free to switch this out for did:plc if you like - you may want to if you expect this Feed Generator to be long-standing and possibly migrating domains.

## Publishing your feed

To publish your feed, simply run `python publish_feed.py`.

To update your feed's display data (name, avatar, description, etc.), just update the relevant variables in `.env` and re-run the script.

After successfully running the script, you should be able to see your feed from within the app, as well as share it by embedding a link in a post (similar to a quote post).

### Via Tailscale

For a local development server, expose its listening port with:

```
tailscale funnel --bg 8080
```

Use the actual port on which the development server is listening. The public
hostname must match `HOSTNAME` in `.env`; otherwise the published `did:web`
identity and the public endpoint do not match.

For a NixOS deployment, keep the service bound locally and configure Funnel
separately for the port selected in `services.feed-generator.port`:

```bash
sudo tailscale funnel --bg <feed-generator-port>
```

The public hostname and feed author DID are configured in
`services.feed-generator` in the NixOS configuration, not through direnv.

## Running the Server

Install Python 3.10+.

Create a virtual environment and install dependencies with `uv`:

```shell
uv venv .venv
source .venv/bin/activate
uv sync
```

If you already have a virtual environment active, just run:

```shell
uv sync
```

`uv sync` installs the pinned dependencies from `uv.lock`.

When working from the repository root, `direnv` can enter the Nix shell and
load `.env` automatically. Run `direnv allow` once, then use `direnv reload`
after editing `.env`.

**Note**: To get the value for `SQLITE_FEED_URI` you need to publish the feed first.

To run a development Flask server:

```shell
export FLASK_APP=server.app
flask run
```

**Warning** The Flask development server is not designed for production use. In production, you should use a production WSGI server such as [`waitress`](https://flask.palletsprojects.com/en/stable/deploying/waitress/) behind a reverse proxy such as NGINX instead.

```shell
uv sync
uv run pip install waitress
waitress-serve --listen=127.0.0.1:8080 server.app:app
```

To run a development server with debugging:

```shell
flask --debug run
```

**Note**: Duplication of data stream instances in debug mode is fine.

**Warning**: If you want to run the server in many workers, you should run Data Stream (Firehose) separately.

### Endpoints

- `/.well-known/did.json`
- `/xrpc/app.bsky.feed.describeFeedGenerator`
- `/xrpc/app.bsky.feed.getFeedSkeleton`


## Checking the Results

Open your browser at:

```
https://bsky.app/profile/<HANDLE>/feed/<RECORD_NAME>
```