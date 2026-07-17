"""Per-feed SurrealQL query strings, keyed by feed URI suffix.

These ports the intent of skyfeed's ``queries.dart`` (the verbatim SurrealQL
strings that are language-agnostic).
"""

from __future__ import annotations

from dataclasses import dataclass
import datetime
from pathlib import Path
import subprocess
from typing import List

QUERY_PATH = Path(__file__).parent / "queries"


def validate_and_load_surrealdb_query(query_filename: str):
    query_file_path = QUERY_PATH / query_filename
    result = subprocess.run(
        ["surreal", "validate", str(query_file_path)], capture_output=True, text=True
    )

    # A non-zero return code means there's a parse/syntax error
    if result.returncode != 0:
        raise ValueError(
            f"SurrealQL Syntax Error in {query_file_path}:\n{result.stderr.strip()}"
        )

    return query_file_path.read_text(encoding="utf-8")


@dataclass(frozen=True)
class FeedQuery:
    """Definition of one SurrealDB-backed feed.

    Attributes:
        sql: The raw SurrealQL statement (single statement so the blocking
            client returns its result unambiguously; uses a subquery rather than
            ``LET``+multi-statement).
        description: Human-readable note for ``docs/surreal_schema.md`` readers.
    """

    sql: str
    description: str
    variables: dict


# Feed registry keyed by the feed rkey (last path segment of the at:// URI).
# app.py / __init__.py build the full feed URI from config.SERVICE_DID + rkey.
QUERIES: dict[str, FeedQuery] = {
    "catch-up": FeedQuery(
        sql=validate_and_load_surrealdb_query("catch-up.surql"),
        description=(
            "Global catch-up feed: posts with recent likes, most-recent-like first. "
            "MVP feed; no per-user variables."
        ),
        variables={},
    ),
    # "discover": FeedQuery(
    #     sql=validate_and_load_surrealdb_query("discover.surql"),
    #     description=(
    #         "Global discover feed: posts with recent likes, most-recent-like first. "
    #         "MVP feed; no per-user variables."
    #     ),
    #     variables={
    #         "max_like_age": {
    #             "default": datetime.timedelta(hours=168),
    #             "type": datetime.timedelta,
    #         }
    #     },
    # ),
    "additive-weighted": FeedQuery(
        sql=validate_and_load_surrealdb_query("additive-weighted-retrieval.surql"),
        description=(
            "Global additive-weighted feed: posts with recent likes, most-recent-like"
            " first. MVP feed; no per-user variables."
        ),
        variables={
            "max_seed_age": {
                "default": datetime.timedelta(hours=168),
                "type": datetime.timedelta,
            },
            "min_recency": {
                "default": datetime.timedelta(hours=168),
                "type": datetime.timedelta,
            },
            "max_candidates": {"default": 1000, "type": int},
            "mydid": {"default": None, "type": str},
            "result_limit": {"default": 10, "type": int},
        },
    ),
}
