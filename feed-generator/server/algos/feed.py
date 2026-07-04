from datetime import datetime
from typing import Callable, Optional

from server import config
from server.database import Post

uri = config.SQLITE_FEED_URI
CURSOR_EOF = "eof"

# Legacy (cursor, limit) -> skeleton dict signature.
LegacySkeletonBuilder = Callable[[Optional[str], int], dict]


def build_sqlite_feed_skeleton(cursor: Optional[str], limit: int) -> dict:
    """Build the legacy SQLite-backed feed skeleton (one page).

    Ranks posts by (indexed_at desc, cid desc) and returns ``{cursor, feed}``.
    The cursor encodes the last returned post's timestamp+cid so the next page
    resumes exactly after it; ``CURSOR_EOF`` signals exhaustion.

    Args:
        cursor: Opaque cursor from a previous page, or None for the first page.
            The sentinel ``CURSOR_EOF`` returns an empty page immediately.
        limit: Maximum number of feed items to return this page.

    Returns:
        A dict ``{"cursor": <str|None>, "feed": [{"post": <uri>}, ...]}``.

    Raises:
        ValueError: If ``cursor`` is malformed (lets app.py answer 400).
    """
    posts = (
        Post.select()
        .order_by(Post.cid.desc())
        .order_by(Post.indexed_at.desc())
        .limit(limit)
    )

    if cursor:
        if cursor == CURSOR_EOF:
            return {"cursor": CURSOR_EOF, "feed": []}
        cursor_parts = cursor.split("::")
        if len(cursor_parts) != 2:
            raise ValueError("Malformed cursor")

        indexed_at, cid = cursor_parts
        # Decode the encoded cursor timestamp. We use microsecond precision (not
        # millisecond) so round-tripping the cursor never loses sub-ms info, which
        # could otherwise make the boundary WHERE clause match nothing on the next
        # page.
        indexed_at = datetime.fromtimestamp(int(indexed_at) / 1_000_000)
        # only select posts that are later in the above defined ordering
        posts = posts.where(
            ((Post.indexed_at == indexed_at) & (Post.cid < cid))
            | (Post.indexed_at < indexed_at)
        )

    feed = [{"post": post.uri} for post in posts]

    cursor = CURSOR_EOF
    last_post = posts[-1] if posts else None
    if last_post:
        # Encode with microsecond precision to round-trip perfectly (see above).
        cursor = f"{int(last_post.indexed_at.timestamp() * 1_000_000)}::{last_post.cid}"

    return {"cursor": cursor, "feed": feed}
