"""Per-user, per-feed storage for :class:`~server.algos.queries.AdditiveWeightedVariables`.

Backed by the SurrealDB ``awr_settings`` table (schema defined in
``indexer/src/database/definitions.rs``). Lets an authenticated user override
the weights/thresholds the ``additive-weighted`` feed algo uses when scoring
candidates for them.

Rows are addressed with a composite record id, ``awr_settings:[feed_uri,
user]`` (mirrors the ``awr_post_count_view``/``awr_like_count_view`` point-get
convention documented alongside the schema), so lookup and upsert are both
O(1) key gets rather than index scans.
"""

from __future__ import annotations

from typing import Any, Optional

from server import surreal
from server.algos.queries import AdditiveWeightedVariables
from server.logger import logger

TABLE_NAME = "awr_settings"

_UPSERT_SQL = """
UPSERT type::record($table, [$feed_uri, <record>$user]) SET
    user = <record>$user,
    feed_uri = $feed_uri,
    content_based_weight = <float>$content_based_weight,
    collaborative_weight = <float>$collaborative_weight,
    following_weight = <float>$following_weight,
    inverse_posting_weight = <float>$inverse_posting_weight,
    recency_weight = <float>$recency_weight,
    popularity_weight = <float>$popularity_weight,
    min_content_based_score = <float>$min_content_based_score,
    min_collaborative_score = <float>$min_collaborative_score,
    min_following_score = <float>$min_following_score,
    min_inverse_posting_score = <float>$min_inverse_posting_score,
    max_age = <duration>$max_age,
    min_likes = <int>$min_likes;
"""

_SELECT_SQL = "SELECT * FROM type::record($table, [$feed_uri, <record>$user]);"


def get_additive_weighted_variables(
    feed_uri: str, requester_did: str
) -> AdditiveWeightedVariables:
    """Return requester_did's stored variables for feed_uri, or the model defaults.

    Args:
        feed_uri: Full ``at://`` URI of the ``additive-weighted`` feed.
        requester_did: The authenticated requester's canonical DID.

    Returns:
        A validated :class:`AdditiveWeightedVariables`. Falls back to bare
        model defaults if no row is stored yet, or if a stored row fails
        validation (e.g. after a field was removed/renamed upstream).
    """
    row = _fetch_row(feed_uri, requester_did)
    if row is None:
        return AdditiveWeightedVariables()
    try:
        return AdditiveWeightedVariables.model_validate(row)
    except Exception:
        logger.exception(
            "Stored awr_settings row failed validation for feed_uri=%s "
            "requester_did=%s; falling back to defaults",
            feed_uri,
            requester_did,
        )
        return AdditiveWeightedVariables()


def set_additive_weighted_variables(
    feed_uri: str, requester_did: str, updates: dict[str, Any]
) -> AdditiveWeightedVariables:
    """Merge updates over the requester's current variables and persist them.

    Args:
        feed_uri: Full ``at://`` URI of the ``additive-weighted`` feed.
        requester_did: The authenticated requester's canonical DID.
        updates: Partial dict of fields to override (e.g. a JSON request
            body). ``max_age``, if present, may be a duration string (e.g.
            ``"48h"``); :class:`~server.algos.queries.ToStringDuration`
            parses it into a :class:`surrealdb.Duration` during validation.

    Returns:
        The newly-stored, fully validated :class:`AdditiveWeightedVariables`.

    Raises:
        pydantic.ValidationError: If the merged fields don't validate (e.g.
            an unknown field name or a value outside the field's type/range).
    """
    current = get_additive_weighted_variables(feed_uri, requester_did)
    merged = {
        name: getattr(current, name) for name in AdditiveWeightedVariables.model_fields
    }
    merged.update(updates)
    new_variables = AdditiveWeightedVariables.model_validate(merged)

    surreal.query(
        _UPSERT_SQL,
        {
            "table": TABLE_NAME,
            "feed_uri": feed_uri,
            "user": surreal.did_to_full_key(requester_did),
            "content_based_weight": new_variables.content_based_weight,
            "collaborative_weight": new_variables.collaborative_weight,
            "following_weight": new_variables.following_weight,
            "inverse_posting_weight": new_variables.inverse_posting_weight,
            "recency_weight": new_variables.recency_weight,
            "popularity_weight": new_variables.popularity_weight,
            "min_content_based_score": new_variables.min_content_based_score,
            "min_collaborative_score": new_variables.min_collaborative_score,
            "min_following_score": new_variables.min_following_score,
            "min_inverse_posting_score": new_variables.min_inverse_posting_score,
            "max_age": new_variables.max_age.to_string(),
            "min_likes": new_variables.min_likes,
        },
    )
    return new_variables


def _fetch_row(feed_uri: str, requester_did: str) -> Optional[dict]:
    """Point-get the raw stored settings row for (feed_uri, requester_did)."""
    result = surreal.query(
        _SELECT_SQL,
        {
            "table": TABLE_NAME,
            "feed_uri": feed_uri,
            "user": surreal.did_to_full_key(requester_did),
        },
    )
    if not result:
        return None
    return result[0]
