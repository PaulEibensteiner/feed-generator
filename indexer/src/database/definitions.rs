use anyhow::Context;
use log::debug;
use serde::{Deserialize, Serialize};
use surrealdb::types::{Datetime, RecordId, SurrealValue};
use surrealdb::{engine::any::Any, Surreal};

/// Database struct for a bluesky profile
#[derive(Debug, Serialize, SurrealValue)]
#[allow(dead_code)]
pub struct BskyProfile {
    #[serde(rename = "displayName")]
    #[surreal(rename = "displayName")]
    pub display_name: Option<String>,
    pub description: Option<String>,
    pub avatar: Option<RecordId>,
    pub banner: Option<RecordId>,
    #[serde(rename = "createdAt")]
    #[surreal(rename = "createdAt")]
    pub created_at: Option<Datetime>,
    #[serde(rename = "seenAt")]
    #[surreal(rename = "seenAt")]
    pub seen_at: Datetime,
    #[serde(rename = "joinedViaStarterPack")]
    #[surreal(rename = "joinedViaStarterPack")]
    pub joined_via_starter_pack: Option<RecordId>,
    pub labels: Option<Vec<String>>,
    #[serde(rename = "pinnedPost")]
    #[surreal(rename = "pinnedPost")]
    pub pinned_post: Option<RecordId>,
    #[serde(rename = "extraData")]
    #[surreal(rename = "extraData")]
    pub extra_data: Option<String>,
}

/// Database struct for a record
#[derive(Debug, Deserialize, SurrealValue)]
#[allow(dead_code)]
pub struct Record {
    id: RecordId,
}

/// Database struct for a jetstream cursor
#[derive(Debug, Serialize, Deserialize, SurrealValue)]
#[allow(dead_code)]
pub struct JetstreamCursor {
    pub time_us: u64,
}

/// Database struct for a jetstream account event
#[derive(Debug, Serialize, Deserialize, SurrealValue)]
pub struct JetstreamAccountEvent {
    pub time_us: u64,
    pub active: bool,
    pub seq: u64,
    pub time: String,
}

/// Database struct for a jetstream identity event
#[derive(Debug, Serialize, Deserialize, SurrealValue)]
pub struct JetstreamIdentityEvent {
    pub time_us: u64,
    pub handle: String,
    pub seq: u64,
    pub time: String,
}

/// Database struct for a bluesky post
#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyPost {
    pub author: RecordId,
    #[serde(rename = "bridgyOriginalUrl")]
    #[surreal(rename = "bridgyOriginalUrl")]
    pub bridgy_original_url: Option<String>,
    #[serde(rename = "createdAt")]
    #[surreal(rename = "createdAt")]
    pub created_at: Datetime,
    pub images: Option<Vec<BskyPostImage>>,
    pub labels: Option<Vec<String>>,
    pub langs: Option<Vec<String>>,
    pub links: Option<Vec<String>>,
    pub mentions: Option<Vec<RecordId>>,
    pub parent: Option<RecordId>,
    pub record: Option<RecordId>,
    pub root: Option<RecordId>,
    pub tags: Option<Vec<String>>,
    pub text: String,
    pub via: Option<String>,
    pub video: Option<BskyPostVideo>,
    #[serde(rename = "extraData")]
    #[surreal(rename = "extraData")]
    pub extra_data: Option<String>,
}

/// Database struct for a bluesky post image
#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyPostImage {
    pub alt: String,
    pub blob: RecordId,
    #[serde(rename = "aspectRatio")]
    #[surreal(rename = "aspectRatio")]
    pub aspect_ratio: Option<BskyPostMediaAspectRatio>,
}

/// Database struct for a bluesky post video
#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyPostVideo {
    pub alt: Option<String>,
    #[serde(rename = "aspectRatio")]
    #[surreal(rename = "aspectRatio")]
    pub aspect_ratio: Option<BskyPostMediaAspectRatio>,
    pub blob: BskyPostVideoBlob,
    pub captions: Option<Vec<BskyPostVideoCaption>>,
}

#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyPostVideoCaption {}

#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyPostVideoBlob {
    pub cid: String,
    #[serde(rename = "mediaType")]
    #[surreal(rename = "mediaType")]
    pub media_type: String,
    pub size: u64,
}

/// Database struct for a bluesky post video aspect ratio
#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyPostMediaAspectRatio {
    pub width: u64,
    pub height: u64,
}

#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyFeed {
    pub uri: String,
    pub author: RecordId,
    pub rkey: String,
    pub did: String,
    #[serde(rename = "displayName")]
    #[surreal(rename = "displayName")]
    pub display_name: String,
    pub description: Option<String>,
    pub avatar: Option<RecordId>,
    #[serde(rename = "createdAt")]
    #[surreal(rename = "createdAt")]
    pub created_at: Datetime,
    #[serde(rename = "extraData")]
    #[surreal(rename = "extraData")]
    pub extra_data: Option<String>,
}

#[derive(Debug, Serialize, SurrealValue)]
pub struct BskyList {
    pub name: String,
    pub purpose: String,
    #[serde(rename = "createdAt")]
    #[surreal(rename = "createdAt")]
    pub created_at: Datetime,
    pub description: Option<String>,
    pub avatar: Option<RecordId>,
    pub labels: Option<Vec<String>>,
    #[serde(rename = "extraData")]
    #[surreal(rename = "extraData")]
    pub extra_data: Option<String>,
}

/// Initialize the database with the necessary definitions
pub async fn init(db: &Surreal<Any>) -> anyhow::Result<()> {
    // define the namespace
    debug!(target: "indexer", "Defining namespace");
    db.query("DEFINE NAMESPACE atp;")
        .await
        .context("Failed to define namespace atp")?;
    db.use_ns("atp").await?;

    // define the database
    debug!(target: "indexer", "Defining database");
    db.query("DEFINE DATABASE atp;")
        .await
        .context("Failed to define database atp")?;
    db.use_ns("atp").use_db("atp").await?;

    // TODO Add all types
    db.query(
        "
DEFINE TABLE did SCHEMAFULL;
DEFINE FIELD handle ON TABLE did TYPE option<string>;
DEFINE FIELD displayName ON TABLE did TYPE option<string>;
DEFINE FIELD description ON TABLE did TYPE option<string>;
DEFINE FIELD avatar ON TABLE did TYPE option<record<blob>>;
DEFINE FIELD banner ON TABLE did TYPE option<record<blob>>;
DEFINE FIELD labels ON TABLE did TYPE option<array<string>>;
DEFINE FIELD joinedViaStarterPack ON TABLE did TYPE option<record<starterpack>>;
DEFINE FIELD pinnedPost ON TABLE did TYPE option<record<post>>;
DEFINE FIELD createdAt ON TABLE did TYPE option<datetime>;
DEFINE FIELD seenAt ON TABLE did TYPE datetime;
DEFINE FIELD extraData ON TABLE did TYPE option<string>;

DEFINE TABLE blob SCHEMALESS TYPE NORMAL;
DEFINE TABLE starterpack SCHEMALESS TYPE NORMAL;
DEFINE TABLE labeler SCHEMALESS TYPE NORMAL;

DEFINE TABLE cursor SCHEMALESS TYPE NORMAL;
DEFINE FIELD time_us ON TABLE cursor TYPE int;

DEFINE TABLE jetstream_identity SCHEMALESS TYPE NORMAL;
DEFINE FIELD time_us ON TABLE jetstream_identity TYPE int;
DEFINE FIELD handle ON TABLE jetstream_identity TYPE string;
DEFINE FIELD seq ON TABLE jetstream_identity TYPE int;
DEFINE FIELD time ON TABLE jetstream_identity TYPE string;

DEFINE TABLE jetstream_account SCHEMALESS TYPE NORMAL;
DEFINE FIELD time_us ON TABLE jetstream_account TYPE int;
DEFINE FIELD active ON TABLE jetstream_account TYPE bool;
DEFINE FIELD seq ON TABLE jetstream_account TYPE int;
DEFINE FIELD time ON TABLE jetstream_account TYPE string;

DEFINE TABLE li_did SCHEMALESS TYPE NORMAL;
DEFINE FIELD time_us ON TABLE li_did TYPE int;
DEFINE FIELD time_dt ON TABLE li_did TYPE datetime;
DEFINE FIELD error ON TABLE li_did TYPE option<string>;

DEFINE TABLE lex_app_bsky_feed_threadgate SCHEMALESS TYPE NORMAL;
DEFINE TABLE lex_app_bsky_graph_starterpack SCHEMALESS TYPE NORMAL;
DEFINE TABLE lex_app_bsky_feed_postgate SCHEMALESS TYPE NORMAL;
DEFINE TABLE lex_chat_bsky_actor_declaration SCHEMALESS TYPE NORMAL;
DEFINE TABLE lex_app_bsky_labeler_service SCHEMALESS TYPE NORMAL;

DEFINE TABLE post SCHEMAFULL;
DEFINE FIELD author ON TABLE post TYPE record<did>;
DEFINE FIELD bridgyOriginalUrl ON TABLE post TYPE option<string>;
DEFINE FIELD createdAt ON TABLE post TYPE datetime;
DEFINE FIELD images ON TABLE post TYPE option<array>;
DEFINE FIELD images.* ON TABLE post TYPE object;
DEFINE FIELD images.*.alt ON TABLE post TYPE string;
DEFINE FIELD images.*.blob ON TABLE post TYPE record<blob>;
DEFINE FIELD images.*.aspectRatio ON TABLE post TYPE option<object>;
DEFINE FIELD images.*.aspectRatio.height ON TABLE post TYPE option<int>;
DEFINE FIELD images.*.aspectRatio.width ON TABLE post TYPE option<int>;
DEFINE FIELD labels ON TABLE post TYPE option<array<string>>;
DEFINE FIELD langs ON TABLE post TYPE option<array<string>>;
DEFINE FIELD links ON TABLE post TYPE option<array<string>>;
DEFINE FIELD mentions ON TABLE post TYPE option<array<record<did>>>;
DEFINE FIELD parent ON TABLE post TYPE option<record<post>>;
DEFINE FIELD record ON TABLE post TYPE option<record>;
DEFINE FIELD root ON TABLE post TYPE option<record<post>>;
DEFINE FIELD tags ON TABLE post TYPE option<array<string>>;
DEFINE FIELD text ON TABLE post TYPE string;
DEFINE FIELD via ON TABLE post TYPE option<string>;
DEFINE FIELD video ON TABLE post TYPE option<object>;
DEFINE FIELD video.alt ON TABLE post TYPE option<string>;
DEFINE FIELD video.aspectRatio ON TABLE post TYPE option<object>;
DEFINE FIELD video.aspectRatio.height ON TABLE post TYPE option<int>;
DEFINE FIELD video.aspectRatio.width ON TABLE post TYPE option<int>;
DEFINE FIELD video.blob ON TABLE post TYPE option<object>;
DEFINE FIELD video.blob.cid ON TABLE post TYPE option<string>;
DEFINE FIELD video.blob.mediaType ON TABLE post TYPE option<string>;
DEFINE FIELD video.blob.size ON TABLE post TYPE option<int>;
DEFINE FIELD video.captions ON TABLE post TYPE option<array<object>>;
DEFINE FIELD extraData ON TABLE post TYPE option<string>;

DEFINE TABLE feed SCHEMAFULL;
DEFINE FIELD uri ON TABLE feed TYPE string;
DEFINE FIELD author ON TABLE feed TYPE record<did>;
DEFINE FIELD rkey ON TABLE feed TYPE string;
DEFINE FIELD did ON TABLE feed TYPE string;
DEFINE FIELD displayName ON TABLE feed TYPE string;
DEFINE FIELD description ON TABLE feed TYPE option<string>;
DEFINE FIELD avatar ON TABLE feed TYPE option<record<blob>>;
DEFINE FIELD createdAt ON TABLE feed TYPE datetime;
DEFINE FIELD extraData ON TABLE feed TYPE option<string>;

DEFINE TABLE list SCHEMAFULL;
DEFINE FIELD name ON TABLE list TYPE string;
DEFINE FIELD purpose ON TABLE list TYPE string;
DEFINE FIELD createdAt ON TABLE list TYPE datetime;
DEFINE FIELD description ON TABLE list TYPE option<string>;
DEFINE FIELD avatar ON TABLE list TYPE option<record<blob>>;
DEFINE FIELD labels ON TABLE list TYPE option<array<string>>;
DEFINE FIELD extraData ON TABLE list TYPE option<string>;


DEFINE TABLE follow SCHEMAFULL TYPE RELATION FROM did TO did;
DEFINE FIELD createdAt ON TABLE follow TYPE datetime;

DEFINE TABLE block SCHEMAFULL TYPE RELATION FROM did TO did;
DEFINE FIELD createdAt ON TABLE block TYPE datetime;

DEFINE TABLE like SCHEMAFULL TYPE RELATION FROM did TO post|feed|list|starterpack|labeler;
DEFINE FIELD createdAt ON TABLE like TYPE datetime;
// very unelegant, data might get out of sync if this value is edited?
DEFINE FIELD subject_id ON TABLE like COMPUTED type::string(meta::id(out));

DEFINE TABLE listitem SCHEMAFULL TYPE RELATION FROM list TO did;
DEFINE FIELD createdAt ON TABLE listitem TYPE datetime;

DEFINE TABLE posts SCHEMAFULL TYPE RELATION FROM did TO post;
DEFINE TABLE replies SCHEMAFULL TYPE RELATION FROM did TO post;

DEFINE TABLE quotes SCHEMAFULL TYPE RELATION FROM post TO post;

DEFINE TABLE replyto SCHEMAFULL TYPE RELATION FROM post TO post;

DEFINE TABLE repost SCHEMAFULL TYPE RELATION FROM did TO post;
DEFINE FIELD createdAt ON TABLE repost TYPE datetime;

// =====================================================================
// PERFORMANCE-ONLY SCHEMA ADDITIONS
//
// Everything below (materialized views, computed fields, indexes,
// functions) exists purely to accelerate specific feed queries -- none
// of it is required for core data integrity. Each entry is annotated
// with the query file(s) under feed-generator/server/algos/queries/
// that depend on it, so unused ones can be identified and pruned later.
// =====================================================================

// --- Generic count views (auto-derived key = out/in of the source edge) ---

// Used by: catch-up.surql, collaborative-filtering.surql
DEFINE TABLE like_count_view TYPE NORMAL AS
SELECT
  count() AS likeCount,
  out AS subject
FROM like
GROUP BY subject;

// Not currently referenced by any query in
// feed-generator/server/algos/queries/ -- kept for parity with
// like_count_view / potential future feeds.
DEFINE TABLE repost_count_view TYPE NORMAL AS
SELECT
  count() AS repostCount,
  out AS subject
  FROM repost
  GROUP BY subject
;

// Not currently referenced by any query in
// feed-generator/server/algos/queries/.
DEFINE TABLE reply_count_view TYPE NORMAL AS
SELECT
  count() AS replyCount,
  out AS subject
  FROM replyto
  GROUP BY subject
;

// Not currently referenced by any query in
// feed-generator/server/algos/queries/.
DEFINE TABLE quote_count_view TYPE NORMAL AS
SELECT
  count() AS quoteCount,
  out AS subject
  FROM quotes
  GROUP BY subject
;

// Not currently referenced by any query in
// feed-generator/server/algos/queries/.
DEFINE TABLE following_count_view TYPE NORMAL AS
SELECT
  count() AS followingCount,
  in AS subject
  FROM follow
  GROUP BY subject
;

// Not currently referenced by any query in
// feed-generator/server/algos/queries/.
DEFINE TABLE follower_count_view TYPE NORMAL AS
SELECT
  count() AS followerCount,
  out AS subject
  FROM follow
  GROUP BY subject
;

// --- additive-weighted-retrieval.surql-only schema ---
// (moved here from the query file itself + debug/migrate_awr_indexes.surql
// so it is applied automatically on every indexer startup instead of
// requiring a manual one-off migration against already-running databases)

// Private views kept separate from like_count_view/... above: they are
// keyed on the raw out/in record (point-get via
// type::record('view', [key]).field), not the subject_id string, and are
// only ever read that way -- see additive-weighted-retrieval.surql for
// the full point-get-vs-correlated-WHERE performance rationale.
// Used by: additive-weighted-retrieval.surql
DEFINE TABLE IF NOT EXISTS awr_post_count_view TYPE NORMAL AS
  SELECT count() AS postCount, in AS subject FROM posts GROUP BY in;
DEFINE TABLE IF NOT EXISTS awr_like_count_view TYPE NORMAL AS
  SELECT count() AS likeCount, out AS subject FROM like GROUP BY out;

// Sargable replacement for `meta::tb(out) = 'post'` filters on `like`
// (idx_like_out_target) and for `in = X AND createdAt > Y` curator-likes
// scans (idx_like_in_created).
// Used by: additive-weighted-retrieval.surql
DEFINE FIELD IF NOT EXISTS target_type ON TABLE like VALUE meta::tb(out) TYPE string;
DEFINE INDEX IF NOT EXISTS idx_like_out_target ON TABLE like FIELDS out, target_type;
DEFINE INDEX IF NOT EXISTS idx_like_in_created ON TABLE like FIELDS in, createdAt;

// Sargable replacement for the `root IS NONE` top-level-post predicate in
// the candidate-pool scan.
// Used by: additive-weighted-retrieval.surql
DEFINE FIELD IF NOT EXISTS is_top_level ON TABLE post VALUE (root IS NONE) TYPE bool;
DEFINE INDEX IF NOT EXISTS idx_post_toplevel_created ON TABLE post FIELDS is_top_level, createdAt;

// --- Per-user, per-feed configurable variables ---
//
// Lets a requester override the weights/thresholds the `additive-weighted`
// feed algo (additive-weighted-retrieval.surql) uses when scoring candidates
// for them. Addressed by feed-generator/server/algos/settings.py via the
// composite record id `awr_settings:[feed_uri, user]` (same point-get
// convention as awr_post_count_view/awr_like_count_view above), so lookup
// and upsert are both O(1) key gets rather than index scans -- no separate
// index is needed since the id itself is already unique per (feed_uri, user).
DEFINE TABLE IF NOT EXISTS awr_settings SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS user ON TABLE awr_settings TYPE record<did>;
DEFINE FIELD IF NOT EXISTS feed_uri ON TABLE awr_settings TYPE string;
DEFINE FIELD IF NOT EXISTS content_based_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD IF NOT EXISTS collaborative_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD IF NOT EXISTS following_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD IF NOT EXISTS inverse_posting_weight ON TABLE awr_settings TYPE float DEFAULT 0.1;
DEFINE FIELD IF NOT EXISTS recency_weight ON TABLE awr_settings TYPE float DEFAULT 0.2;
DEFINE FIELD IF NOT EXISTS popularity_weight ON TABLE awr_settings TYPE float DEFAULT 0.1;
DEFINE FIELD IF NOT EXISTS min_content_based_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD IF NOT EXISTS min_collaborative_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD IF NOT EXISTS min_following_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD IF NOT EXISTS min_inverse_posting_score ON TABLE awr_settings TYPE float DEFAULT 0.0;
DEFINE FIELD IF NOT EXISTS max_age ON TABLE awr_settings TYPE duration DEFAULT 24h;
DEFINE FIELD IF NOT EXISTS min_likes ON TABLE awr_settings TYPE int DEFAULT 0;
// Always recomputed on every UPSERT regardless of what a SET clause supplies.
DEFINE FIELD IF NOT EXISTS updatedAt ON TABLE awr_settings TYPE datetime VALUE time::now();

// --- Feed-access allowlist ---
//
// feed-generator/server/auth.py::validate_auth denies (403) any requester
// whose DID has no row here, even with an otherwise-valid JWT. Keyed by the
// same plc_.../web_... key form as `did` (see server/surreal.py::did_to_key)
// for an O(1) point-get. No rows are seeded here -- granting access is a
// manual operator task, e.g.:
//   UPSERT type::record('authorized_user', 'plc_<hex>') SET did = did:plc_<hex>;
DEFINE TABLE IF NOT EXISTS authorized_user SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS did ON TABLE authorized_user TYPE record<did>;
DEFINE FIELD IF NOT EXISTS addedAt ON TABLE authorized_user TYPE datetime DEFAULT time::now();
        ", // record<one | two>
    )
    .await?;

    Ok(())
}
