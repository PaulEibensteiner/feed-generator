"""Per-feed SurrealQL query strings, keyed by feed URI suffix.

These ports the intent of skyfeed's ``queries.dart`` (the verbatim SurrealQL
strings that are language-agnostic).
"""

from __future__ import annotations

from dataclasses import dataclass
import datetime
from pathlib import Path
import subprocess
from typing import Annotated, Generic, List, TypeVar

from pydantic import BaseModel, BeforeValidator, Field, PlainSerializer
import surrealdb

QUERY_PATH = Path(__file__).parent / "queries"

TVariables = TypeVar("TVariables", bound=BaseModel)


def validate_and_load_surrealdb_query(query_filename: str):
    query_file_path = QUERY_PATH / query_filename
    query_text = query_file_path.read_text(encoding="utf-8")
    result = subprocess.run(
        ["surreal", "validate", "--stdin"],
        input=query_text,
        capture_output=True,
        text=True,
    )

    # A non-zero return code means there's a parse/syntax error
    if result.returncode != 0:
        raise ValueError(
            f"SurrealQL Syntax Error in {query_file_path}:\n{result.stderr.strip()}"
        )

    return query_text


def _parse_duration(value: object) -> object:
    """Let a plain duration string (e.g. "48h") validate as a Duration."""
    return surrealdb.Duration.parse(value) if isinstance(value, str) else value


ToStringDuration = Annotated[
    surrealdb.Duration,
    BeforeValidator(_parse_duration),
    PlainSerializer(lambda x: x.to_string(), return_type=str),
]


class FeedQuery(BaseModel, Generic[TVariables]):
    sql: str
    description: str
    variables: TVariables


class AdditiveWeightedVariables(BaseModel):
    content_based_weight: float = 0.2
    collaborative_weight: float = 0.2
    following_weight: float = 0.2
    inverse_posting_weight: float = 0.1
    recency_weight: float = 0.2
    popularity_weight: float = 0.1

    min_content_based_score: float = 0.0
    min_collaborative_score: float = 0.0
    min_following_score: float = 0.0
    min_inverse_posting_score: float = 0.0
    max_age: ToStringDuration = surrealdb.Duration.parse("24h")
    min_likes: int = 0


class AdditiveWeighted(FeedQuery[AdditiveWeightedVariables]):
    sql: str = Field(
        default_factory=lambda: validate_and_load_surrealdb_query(
            "additive-weighted-retrieval.surql"
        )
    )
    description: str = "TBD"
    variables: AdditiveWeightedVariables = Field(
        default_factory=AdditiveWeightedVariables
    )


class CatchUpVariables(BaseModel):
    max_age: ToStringDuration = surrealdb.Duration.parse("24h")
    result_limit: int = 10


class CatchUp(FeedQuery[CatchUpVariables]):
    sql: str = Field(
        default_factory=lambda: validate_and_load_surrealdb_query("catch-up.surql")
    )
    description: str = Field(
        default=(
            "Global catch-up feed: posts with recent likes, most-recent-like first. "
            "MVP feed."
        )
    )
    variables: CatchUpVariables = Field(default_factory=CatchUpVariables)


# Feed registry keyed by the feed rkey (last path segment of the at:// URI).
# app.py / __init__.py build the full feed URI from config.SERVICE_DID + rkey.
QUERIES = {"catch-up": CatchUp, "additive-weighted": AdditiveWeighted}
