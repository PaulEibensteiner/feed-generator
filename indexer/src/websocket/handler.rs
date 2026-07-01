use anyhow::Context;
use log::info;

use crate::database;

use super::{events, SharedState};

const MAX_EVENT_SNIPPET_BYTES: usize = 280;

fn parse_json_string_field(msg: &str, key: &str) -> Option<String> {
    let needle = format!("\"{}\":\"", key);
    let start = msg.find(&needle)? + needle.len();
    let rest = &msg[start..];
    let end = rest.find('"')?;
    Some(rest[..end].to_string())
}

fn event_parse_hint(msg: &str) -> String {
    let kind = parse_json_string_field(msg, "kind").unwrap_or_else(|| "<missing>".to_string());
    let operation =
        parse_json_string_field(msg, "operation").unwrap_or_else(|| "<missing>".to_string());
    let collection =
        parse_json_string_field(msg, "collection").unwrap_or_else(|| "<missing>".to_string());
    let did = parse_json_string_field(msg, "did").unwrap_or_else(|| "<missing>".to_string());

    let snippet: String = msg.chars().take(MAX_EVENT_SNIPPET_BYTES).collect();
    let snippet = snippet.replace('\n', "\\n").replace('\r', "");
    let suffix = if msg.chars().count() > MAX_EVENT_SNIPPET_BYTES {
        "..."
    } else {
        ""
    };

    format!(
        "kind={}, operation={}, collection={}, did={}, bytes={}, snippet=\"{}{}\"",
        kind,
        operation,
        collection,
        did,
        msg.len(),
        snippet,
        suffix
    )
}

/// Handle a message from the websocket in parallel
pub async fn handle_message(
    state: &SharedState,
    msg: String,
    update_cursor: bool,
) -> anyhow::Result<()> {
    // parse event
    let parse_hint = event_parse_hint(&msg);
    let event = match events::parse_event(msg)
        .with_context(|| format!("Failed to parse event payload ({})", parse_hint))
    {
        Ok(event) => event,
        Err(err) => {
            // Unsupported/custom lexicons are expected on the firehose.
            info!(target: "indexer", "Skipping unparseable event: {:#}", err);
            return Ok(());
        }
    };

    // update cursor
    let time = match &event {
        events::Kind::CommitEvent { time_us, .. } => *time_us,
        events::Kind::IdentityEvent { time_us, .. } => *time_us,
        events::Kind::KeyEvent { time_us, .. } => *time_us,
    };
    state.update_cursor(time);
    if update_cursor {
        database::write_cursor(&state.db, &state.host, time)
            .await
            .context("Unable to write cursor to database!")?;
    }

    database::handlers::handle_event(&state.db, event)
        .await
        .context("Unable to handle event")?;

    Ok(())
}
