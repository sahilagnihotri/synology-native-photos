//! SYNO.Foto.Download / SYNO.FotoTeam.Download, `method=download`.
//!
//! READ-ONLY: this module only fetches the original full-resolution bytes
//! for an asset. It never deletes, edits, or otherwise mutates anything on
//! the NAS.
//!
//! Like `thumbnail.rs`, a successful download answers with the raw file
//! bytes (not a JSON envelope), and only falls back to the usual
//! `{"success":false,"error":{...}}` JSON shape when the request itself
//! fails (bad unit_id, bad cache_key, expired session, ...). Telling the
//! two apart is done purely by `Content-Type`. That dual-mode handling
//! lives once in `envelope::map_binary_or_error` and is reused here rather
//! than duplicated — this was flagged in the pre-flight scan as the dedup
//! point shared with `thumbnail.rs`.
//!
//! PATH DEVIATION FROM THE ORIGINAL TASK BRIEF: the brief's snippet posts to
//! a standalone `/photo/webapi/entry.cgi` path. That is superseded by the
//! verified fact recorded in `documentation/phase0-probe-results.md` and
//! already encoded in `transport.rs`/`thumbnail.rs`: every `SYNO.*` API,
//! including `SYNO.Foto(Team).Download`, is dispatched through the single
//! shared CGI entry point at `/webapi/entry.cgi` (`transport.entry_url()`),
//! not a `/photo/...`-prefixed path. This function follows the verified
//! path, not the brief.
//!
//! VERIFIED against the real NAS (via the thumbnail endpoint, which shares
//! the same identity requirement): `unit_id` is a distinct field from the
//! browse item `id`, taken from `additional.thumbnail.unit_id`, and it is
//! `unit_id`, not the item id, that these endpoints require. Callers must
//! pass `Asset.unit_id`, never `Asset.id`.
//!
//! UNVERIFIED PARAM-NAME ASSUMPTIONS remaining (no live download probe yet,
//! confirm at first real login): `unit_id` wrapped as a single-element
//! array (`unit_id=[101]`) and `cache_key` as returned by
//! `browse::list_items`, following the brief and community-client
//! precedent (see `documentation/research/2026-07-23-feasibility-research.md`),
//! not a captured real response.
//!
//! The body goes to the caller's `Write` piece by piece, because a video can be
//! larger than the memory. After an error the target may hold a part of the
//! file, so the caller must throw it away.

use crate::envelope::{is_binary, map_binary_or_error};
use crate::namespace::download_api;
use crate::transport::Transport;
use models::{CoreError, Space};

/// `SYNO.Foto.Download` / `SYNO.FotoTeam.Download`, `method=download`.
/// Fetches the ORIGINAL full-resolution file bytes for an asset. Space-aware:
/// the API name is resolved via `namespace::download_api`. READ-ONLY: never
/// deletes or mutates anything on the NAS. Writes the file to `target`.
///
/// `syno_token` is `Session.syno_token` from login, sent as the
/// `X-SYNO-TOKEN` header when present (DSM's CSRF check on top of `_sid`;
/// without it a token-auth session gets rejected with synology error 119).
/// Pass `None` to omit the header entirely.
#[allow(clippy::too_many_arguments)]
pub async fn download_original(
    transport: &Transport,
    sid: &str,
    space: Space,
    unit_id: i64,
    cache_key: &str,
    version: u32,
    syno_token: Option<&str>,
    target: &mut (dyn std::io::Write + Send),
) -> Result<(), CoreError> {
    transport.throttle().await;
    let query: Vec<(&str, String)> = vec![
        ("api", download_api(space).to_string()),
        ("version", version.to_string()),
        ("method", "download".to_string()),
        ("unit_id", format!("[{unit_id}]")),
        ("cache_key", cache_key.to_string()),
        ("_sid", sid.to_string()),
    ];
    let mut request = transport.client().get(transport.entry_url()).query(&query);
    if let Some(token) = syno_token {
        request = request.header("X-SYNO-TOKEN", token);
    }
    let mut response = request
        .send()
        .await
        .map_err(|e| crate::transport::network_error("download request failed", e))?;
    let status = response.status();
    let content_type = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.to_string());
    if status.is_success() && is_binary(content_type.as_deref()) {
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| crate::transport::network_error("reading download body failed", e))?
        {
            target.write_all(&chunk).map_err(|e| CoreError::Storage {
                message: e.to_string(),
            })?;
        }
        return Ok(());
    }
    // An error answer, which is small.
    let bytes = response
        .bytes()
        .await
        .map_err(|e| crate::transport::network_error("reading download body failed", e))?;
    if !status.is_success() {
        // A non-2xx body is never the original: a proxy's "Service
        // Unavailable" page must not reach duplicate-before-edit as file
        // bytes. A DSM JSON error envelope keeps its specific mapping.
        map_binary_or_error(content_type.as_deref(), &bytes)?;
        return Err(CoreError::UnexpectedResponse {
            message: format!("download failed (HTTP {})", status.as_u16()),
        });
    }
    map_binary_or_error(content_type.as_deref(), &bytes)?;
    Err(CoreError::UnexpectedResponse {
        message: "download answered without a file".into(),
    })
}
