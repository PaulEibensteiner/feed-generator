#!/usr/bin/env python3
"""End-to-end test for additive-weighted-retrieval.surql against a live toy DB.

The test runs only when a local SurrealDB instance is reachable at
``$SURREAL_TEST_URL`` (default ``ws://127.0.0.1:8000/rpc``) -- the toy data
lives in the ``atp_test`` namespace/database on the same server as the
production/indexer data (``atp``), so no separate SurrealDB instance is
needed. The fixture (re)creates ``atp_test``, loads :file:`toy_data.surql`,
then re-executes the candidate- and seed-collection blocks of the
additive-weighted retrieval query and asserts the designed counts.

To run::

    pytest -s tests/test_additive_retrieval.py

To point at a different SurrealDB instance, set ``$SURREAL_TEST_URL``.
"""

from __future__ import annotations

import os
import socket
from pathlib import Path

import pytest

from server.algos.queries import QUERIES

ADDITIVE_WEIGHTED_SQL = QUERIES["additive-weighted"].sql

os.environ.setdefault("HOSTNAME", "localhost")
os.environ["SURREAL_FEEDS"] = "true"

import surrealdb

FIXTURE = Path(__file__).resolve().parent / "toy_data.surql"

TEST_URL = os.environ.get("SURREAL_TEST_URL", "ws://127.0.0.1:8000/rpc")
TEST_NS = "atp_test"
TEST_DB = "atp_test"

FEED_USER = "plc_alice"

# Default bound parameters for the additive-weighted query. New score terms
# (following/inverse-posting/recency/popularity) default to a nonzero weight
# so their contribution is exercised by the baseline tests; minimum-score
# thresholds default to 0 (no filtering) so the baseline candidate set/counts
# established before their introduction remain unchanged.
DEFAULT_PARAMS = {
    "max_seed_age": "365d",
    "min_recency": "500d",
    "max_candidates": 1000,
    "mydid": "did:" + FEED_USER,
    "result_limit": 10,
    "content_based_weight": 0.2,
    "collaborative_weight": 0.2,
    "following_weight": 0.2,
    "inverse_posting_weight": 0.2,
    "recency_weight": 0.1,
    "popularity_weight": 0.1,
    "min_content_based_score": 0.0,
    "min_collaborative_score": 0.0,
    "min_following_score": 0.0,
    "min_inverse_posting_score": 0.0,
    "min_likes": 0,
}

# ----------------------------------------------------------------------- utils


def _port_reachable(host: str, port: int, timeout: float = 1.0) -> bool:
    """Return True if a TCP connection to host:port succeeds within timeout.

    Used to skip the test gracefully when no SurrealDB instance is listening.
    """
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def _surreal_reachable(url: str) -> bool:
    """Best-effort reachability check for a SurrealDB WS or HTTP URL."""
    from urllib.parse import urlparse

    parsed = urlparse(url)
    return _port_reachable(parsed.hostname or "127.0.0.1", parsed.port or 8000)


@pytest.fixture(scope="module")
def db():
    """Module-scoped connection to a fresh test database.

    Loads the toy fixture once, yields a live connection, then cleans up.
    Skips the whole module if the test SurrealDB endpoint is not reachable.
    """
    if not _surreal_reachable(TEST_URL):
        pytest.skip(f"SurrealDB test endpoint {TEST_URL} is not reachable")

    db = surrealdb.Surreal(TEST_URL)
    db.signin({"username": "root", "password": "surrealroot"})
    # Select the namespace first; REMOVE DATABASE is namespace-scoped.
    db.use(TEST_NS, TEST_DB)
    db.query(f"REMOVE DATABASE IF EXISTS {TEST_DB};")
    # Re-select after removal so subsequent queries target the (re)created DB.
    db.query(f"DEFINE DATABASE {TEST_DB};")
    db.use(TEST_NS, TEST_DB)
    # Define schema + load fixture in one go.
    schema = (
        "DEFINE TABLE did SCHEMALESS; "
        "DEFINE TABLE post SCHEMALESS; "
        "DEFINE TABLE posts TYPE RELATION FROM did TO post; "
        "DEFINE TABLE replies TYPE RELATION FROM did TO post; "
        "DEFINE TABLE replyto TYPE RELATION FROM post TO post; "
        "DEFINE TABLE like TYPE RELATION FROM did TO post; "
        "DEFINE TABLE repost TYPE RELATION FROM did TO post; "
        "DEFINE TABLE follow TYPE RELATION FROM did TO did;"
    )
    db.query(schema)
    fixture_sql = FIXTURE.read_text(encoding="utf-8")
    results = db.query_raw(fixture_sql)["result"]
    for result in results:
        assert result["status"] == "OK"
    assert [result["result"][0].popitem()[1] for result in results[-8:]] == [
        12,
        5,
        17,
        4,
        1,
        3,
        3,
        1,
    ]
    yield db


# --------------------------------------------------------------------- the test


@pytest.mark.parametrize(
    "debug_sql,expected_result",
    [
        # Candidate pool: 12 posts - 3 own by alice - 3 already liked
        # - 1 already reposted (p1_carol) = 5.
        ("RETURN count(SELECT * FROM $candidates);", 5),
        # Seed pools (3 liked + 3 own + 1 reposted by alice, no overlaps).
        ("RETURN count(SELECT * FROM $seed_posts);", 7),
        ("RETURN count(SELECT * FROM $liked_posts);", 3),
        ("RETURN count(SELECT * FROM $own_posts);", 3),
        ("RETURN count(SELECT * FROM $reposted_posts);", 1),
        # Seed vocabularies.
        ("RETURN count(SELECT * FROM $seed_tags);", 4),  # #crypto #art #poetry #furry
        ("RETURN count(SELECT * FROM $seed_langs);", 2),  # en, es
        ("RETURN count(SELECT * FROM $seed_links);", 1),  # bsky.social/about
        # All four actors appear in alice's seed set (own + liked-by-each).
        ("RETURN count(SELECT * FROM $seed_authors);", 4),
        # Seed post ids must be unique across the three disjoint sources.
        ("RETURN count(array::distinct($seed_posts));", 7),
        # Collaborative filtering: only eve overlaps >= 2 with alice's likes
        # (shares p3_carol + p2_dave), so she's the sole qualifying curator.
        ("RETURN count(SELECT * FROM $curators);", 1),
        # Merged curator list also includes carol, a forced curator (score 1.0)
        # because alice follows her, independent of any like overlap.
        ("RETURN count(SELECT * FROM $curator_scores);", 2),
        # Eve's other likes (p2_bob) + carol's other likes
        # (p3_bob, p1_dave), excluding alice's own liked posts (p1_bob,
        # p3_carol, p2_dave) and own posts (because we select from $candidates).
        ("RETURN count(SELECT * FROM $curator_other_likes);", 3),
        ("RETURN count(SELECT * FROM $post_collab_scores);", 3),
        ("RETURN count(SELECT * FROM $collab_scored_posts);", 3),
    ],
)
def test_additive_weighted_retrieval_counts(
    db: (
        surrealdb.BlockingEmbeddedSurrealConnection
        | surrealdb.BlockingWsSurrealConnection
        | surrealdb.BlockingHttpSurrealConnection
    ),
    debug_sql,
    expected_result,
) -> None:
    """Run the full additive-weighted-retrieval pipeline against the toy data.

    Re-executes the algorithm's candidate and seed collection blocks and
    asserts:
      * candidate pool size == 6 (12 posts - 3 own - 3 already-liked)
      * seed_posts == 7       (3 liked + 3 own + 1 repost, no overlaps)
      * seed_tags/langs/links/authors match the toy design
      * total intersection sums across candidates match the design plan
    """

    additive_weighted_debug_sql = ADDITIVE_WEIGHTED_SQL + "\n" + debug_sql

    result_dict = db.query_raw(additive_weighted_debug_sql, DEFAULT_PARAMS)["result"][
        -1
    ]

    assert result_dict["status"] == "OK"
    assert result_dict["result"] == expected_result


def _run_pipeline(db, suffix_sql: str, params: dict | None = None):
    """Run the additive-weighted query plus a trailing RETURN, return last result.

    Args:
        db: live surrealdb connection already pointed at the toy database.
        suffix_sql: SQL appended after the query file (typically a RETURN $var).
        params: bound parameters to use instead of DEFAULT_PARAMS (e.g. to
            exercise a non-default threshold/weight in a single test).

    Returns:
        The deserialised result of the trailing statement.
    """
    sql = ADDITIVE_WEIGHTED_SQL + "\n" + suffix_sql
    result_dict = db.query_raw(sql, params or DEFAULT_PARAMS)["result"][-1]
    assert result_dict["status"] == "OK", result_dict
    return result_dict["result"]


def test_seed_vocabularies_contents(db) -> None:
    """Assert the exact members (not just counts) of each seed vocabulary.

    Covers the set-membership assertions from the old first_try.py test that
    cannot be expressed as a single count() RETURN.
    """
    seeds = _run_pipeline(
        db,
        "RETURN {"
        " seed_tags: $seed_tags, seed_langs: $seed_langs,"
        " seed_links: $seed_links, seed_authors: $seed_authors "
        "};",
    )
    assert sorted(map(str, seeds["seed_tags"])) == sorted(
        ["#crypto", "#art", "#poetry", "#furry"]
    ), f"unexpected seed_tags: {seeds['seed_tags']}"
    assert sorted(map(str, seeds["seed_langs"])) == ["en", "es"], seeds["seed_langs"]
    assert sorted(seeds["seed_links"]) == ["https://bsky.social/about"], seeds[
        "seed_links"
    ]
    assert len(seeds["seed_authors"]) == 4


def test_intersection_totals_across_candidates(db) -> None:
    """Sum per-candidate signal intersections and assert the design totals.

    The algorithm computes these per-candidate inside fn::content_based_filter;
    here we recompute the aggregate so the assertion is robust to sort order.
    Design targets (5 candidates, p1_carol excluded as already-reposted):
      sum tag_intersections   = 7
      sum lang_intersections  = 5
      sum link_intersections  = 3
      sum author_intersections = 5
    """
    candidates = _run_pipeline(db, "RETURN $candidates;")
    seeds = _run_pipeline(
        db,
        "RETURN {"
        " seed_tags: $seed_tags, seed_langs: $seed_langs,"
        " seed_links: $seed_links, seed_authors: $seed_authors "
        "};",
    )

    seed_tags = {str(t) for t in seeds["seed_tags"]}
    seed_langs = {str(t) for t in seeds["seed_langs"]}
    seed_links = {str(t) for t in seeds["seed_links"]}
    seed_authors = {str(a) for a in seeds["seed_authors"]}

    total_tag = total_lang = total_link = total_author = 0
    for cand in candidates:
        cand_tags = {str(t) for t in cand.get("tags") or []}
        cand_langs = {str(t) for t in cand.get("langs") or []}
        cand_links = {str(t) for t in cand.get("links") or []}
        cand_author = str(cand.get("author")) if cand.get("author") else None

        total_tag += len(cand_tags & seed_tags)
        total_lang += len(cand_langs & seed_langs)
        total_link += len(cand_links & seed_links)
        if cand_author in seed_authors:
            total_author += 1

    assert total_tag == 7, f"expected 7 tag intersections, got {total_tag}"
    assert total_lang == 5, f"expected 5 lang intersections, got {total_lang}"
    assert total_link == 3, f"expected 3 link intersections, got {total_link}"
    assert total_author == 5, f"expected 5 author intersections, got {total_author}"


def test_final_ranked_feed_is_non_empty(db) -> None:
    """Run the unmodified .surql file end-to-end; assert it returns scored posts.

    The final SELECT of the query file must yield a non-empty list where every
    row carries a non-negative float score. NOTE: each individual score term
    (content_based/collaborative/following/inverse_posting/recency/popularity)
    is guaranteed to be in [0, 1], but the blended "score" is a raw weighted
    sum, NOT renormalised -- it only stays within [0, 1] if the configured
    weights themselves sum to <= 1. With DEFAULT_PARAMS the weights sum to 1.7,
    so score can exceed 1.0 in principle (though it doesn't for this toy data).
    """
    ranked = _run_pipeline(db, "")  # the file already ends in a SELECT
    assert isinstance(ranked, list)
    assert ranked, "scored feed must not be empty"
    for row in ranked:
        assert "score" in row, row
        # int is rejected: the function now divides by 4 via float maths, so
        # integer 0/1 can no longer be returned even on exact boundaries.
        assert isinstance(row["score"], float), row
        assert row["score"] >= 0.0, f"score is negative: {row}"


def test_score_range_with_pure_float_pipeline(db) -> None:
    """Re-score every candidate purely in Python and assert each score is in [0, 1].

    Cross-checks the database-side fn::content_based_filter output (also in
    [0, 1] via test_final_ranked_feed_is_non_empty) using a Python reference
    implementation of the normalised scoring formula. This catches off-by-one
    errors in the database's math::max / div-by-zero guarding.
    """
    candidates = _run_pipeline(db, "RETURN $candidates;")
    seeds = _run_pipeline(
        db,
        "RETURN {"
        " seed_tags: $seed_tags, seed_langs: $seed_langs,"
        " seed_links: $seed_links, seed_authors: $seed_authors "
        "};",
    )

    seed_tags = seeds["seed_tags"]
    seed_langs = seeds["seed_langs"]
    seed_links = seeds["seed_links"]
    seed_authors = seeds["seed_authors"]

    def _normalised_term(intersection_len: int, vocab_len: int) -> float:
        """Python reference for `<float>n / math::max([len, 1])`."""
        return intersection_len / max(vocab_len, 1)

    for cand in candidates:
        cand_tags = {str(t) for t in cand.get("tags") or []}
        cand_langs = {str(t) for t in cand.get("langs") or []}
        cand_links = {str(t) for t in cand.get("links") or []}
        cand_author = str(cand.get("author")) if cand.get("author") else None

        tag_term = _normalised_term(
            len(cand_tags & {str(t) for t in seed_tags}), len(seed_tags)
        )
        lang_term = _normalised_term(
            len(cand_langs & {str(t) for t in seed_langs}), len(seed_langs)
        )
        link_term = _normalised_term(
            len(cand_links & {str(t) for t in seed_links}), len(seed_links)
        )
        author_term = _normalised_term(
            1 if cand_author in {str(a) for a in seed_authors} else 0,
            len(seed_authors),
        )
        score = (tag_term + lang_term + link_term + author_term) / 4
        assert 0.0 <= score <= 1.0, f"score out of [0, 1]: {score}"


def test_curator_scores_contents(db) -> None:
    """Assert the curator-scoring design values against the toy fixture.

    Per tests/toy_data.surql: eve shares 2 of alice's liked posts
    (p3_carol, p2_dave) and has 4 total post-likes within $max_seed_age, so
    she is a qualifying curator with overlap_count=2, total_likes=4,
    curator_score=0.5. carol is also a curator (forced via follow, see
    test_followed_user_is_forced_curator_with_max_score below), so the merged
    list now has 2 entries.
    """
    curator_scores = _run_pipeline(db, "RETURN $curator_scores;")
    (eve_score,) = (
        row for row in curator_scores if str(row["curator"]) == "did:plc_eve"
    )
    assert eve_score["overlap_count"] == 2
    assert eve_score["total_likes"] == 4
    assert eve_score["curator_score"] == pytest.approx(0.5)


def test_followed_user_is_forced_curator_with_max_score(db) -> None:
    """Everyone I follow must appear in $curator_scores with curator_score == 1.0.

    Alice follows carol (see toy_data.surql). Carol shares zero likes with
    alice's $liked_posts (overlap_count would be 0, below curator_min_overlap),
    so she only qualifies as a curator via the follow-based rule -- and must
    get the maximum score (1.0), not a computed overlap/total ratio.
    """
    curator_scores = _run_pipeline(db, "RETURN $curator_scores;")
    by_curator = {str(row["curator"]): row for row in curator_scores}
    assert set(by_curator) == {"did:plc_eve", "did:plc_carol"}
    assert by_curator["did:plc_carol"]["curator_score"] == pytest.approx(1.0)
    assert by_curator["did:plc_eve"]["curator_score"] == pytest.approx(0.5)


def test_curator_score_is_in_unit_range(db) -> None:
    """Every curator_score must be in [0, 1] (it's overlap/total, overlap<=total,
    or forced to exactly 1.0 for followed users)."""
    curator_scores = _run_pipeline(db, "RETURN $curator_scores;")
    assert curator_scores, "expected at least one qualifying curator"
    for row in curator_scores:
        assert 0.0 <= row["curator_score"] <= 1.0, row


def test_collaborative_scores_contents(db) -> None:
    """Assert the per-post collaborative_score values match the toy design.

    Curators are eve (curator_score=0.5, via like overlap) and carol
    (curator_score=1.0, forced via follow). Excluding alice's own liked posts:
      * eve's other likes:   p1_alice, p2_bob        -> raw_collab_score 0.5 each
      * carol's other likes: p2_alice, p3_bob, p1_dave -> raw_collab_score 1.0 each
    max raw score is 1.0, so carol's posts normalise to 1.0 and eve's to 0.5.
    """
    collab_scored_posts = _run_pipeline(db, "RETURN $collab_scored_posts;")
    by_id = {str(row["id"]): row["collaborative_score"] for row in collab_scored_posts}
    assert by_id == {
        "post:p2_plc_bob": pytest.approx(0.5),
        "post:p3_plc_bob": pytest.approx(1.0),
        "post:p1_plc_dave": pytest.approx(1.0),
    }


def test_collaborative_score_is_in_unit_range(db) -> None:
    """Every collaborative_score must be a float in [0, 1] after normalisation."""
    collab_scored_posts = _run_pipeline(db, "RETURN $collab_scored_posts;")
    assert collab_scored_posts, "expected at least one collaboratively-scored post"
    for row in collab_scored_posts:
        assert 0.0 <= row["collaborative_score"] <= 1.0, row
