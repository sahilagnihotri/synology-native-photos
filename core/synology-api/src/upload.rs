//! SYNO.FileStation.Upload, `method=upload`.
//!
//! ADD-ONLY: this module only ever WRITES A NEW FILE into a folder. It never
//! deletes, overwrites, or otherwise mutates an existing file. The edited-photo
//! save flow (see `photoscore::save_edited_photo`) uses it to land the edited
//! copy as a brand-new asset alongside the untouched original, upholding the
//! project's non-destructive-edit invariant: the original NAS file is never
//! written to. `overwrite` is pinned to `false` here so the call fails closed
//! rather than clobbering a file if a name ever collides.
//!
//! CRITICAL request-shape facts, VERIFIED live against the real NAS (recorded
//! in the feature brief's reconnaissance) and easy to get wrong:
//!
//! - The SynoToken (CSRF token) MUST travel in the URL QUERY STRING
//!   (`?SynoToken=...`), not only as the `X-SYNO-TOKEN` header. With the header
//!   alone DSM answers a token-auth session with error 119, exactly like the
//!   read/state-change calls elsewhere in this crate, but for Upload the header
//!   is not enough on its own. We send BOTH (query + header); the query is the
//!   part DSM actually honors for this endpoint.
//! - The file part MUST be the LAST part in the multipart body. DSM parses the
//!   preceding text fields (api/version/method/path/create_parents/overwrite)
//!   as the upload parameters and treats the first file part it sees as the
//!   payload; placing the file last guarantees every parameter is in hand
//!   before the bytes arrive. `reqwest::multipart::Form` preserves insertion
//!   order, so adding the file part last is what puts it last on the wire.
//! - `create_parents=true` so the destination folder (e.g. a dedicated
//!   `.../Edited` directory) is created on demand rather than the upload
//!   failing because the folder does not exist yet.
//!
//! `Transport::post_form`/`post_form_text` only speak
//! `application/x-www-form-urlencoded`, so this builds the multipart request
//! directly off the public `transport.client()` + `transport.entry_url()`, the
//! same escape hatch `download.rs`/`thumbnail.rs` use for their raw requests.
//! The bare-`{"success":true}` response is decoded through
//! `decode_fs_write_success` (tolerant of a missing/extra `data`, still fails
//! closed on `success:false`).

use crate::envelope::decode_fs_write_success;
use crate::transport::Transport;
use models::CoreError;
use std::time::Duration;

/// Uploads `bytes` as a NEW file named `filename` into `dest_folder_path` via
/// `SYNO.FileStation.Upload` (`method=upload`). ADD-ONLY: `overwrite=false` and
/// `create_parents=true`, so this never clobbers an existing file and creates
/// the destination folder on demand.
///
/// `syno_token` is `Session.syno_token` from login; it is sent BOTH as the
/// `SynoToken` query parameter (which DSM honors for this endpoint) and as the
/// `X-SYNO-TOKEN` header. Pass `None` to omit both (DSM will then reject a
/// token-auth session with error 119, surfaced as a `CoreError`).
///
/// Fails closed on any non-success envelope (`decode_fs_write_success`, whose
/// File Station table reads 400 and up as file errors, not login ones), and on
/// a success envelope that flags the file as skipped (`data.blSkip`), since a
/// skip stores nothing.
pub async fn upload_file(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    dest_folder_path: &str,
    filename: &str,
    bytes: &[u8],
) -> Result<(), CoreError> {
    transport.throttle().await;

    // The file part is added LAST so it is last on the wire (see module doc);
    // reqwest's multipart Form preserves insertion order.
    let file_part = reqwest::multipart::Part::bytes(bytes.to_vec())
        .file_name(filename.to_string())
        .mime_str("application/octet-stream")
        .map_err(|e| crate::transport::network_error("could not build upload file part", e))?;
    let form = reqwest::multipart::Form::new()
        .text("api", "SYNO.FileStation.Upload")
        .text("version", "2")
        .text("method", "upload")
        .text("path", dest_folder_path.to_string())
        .text("create_parents", "true")
        .text("overwrite", "false")
        .part("file", file_part);

    // Auth in the query string: `_sid` plus the SynoToken DSM requires here.
    let mut query: Vec<(&str, &str)> = vec![("_sid", sid)];
    if let Some(token) = syno_token {
        query.push(("SynoToken", token));
    }

    // The limit of an ordinary request would cut off a large file. This one
    // allows for a slow line: a minute, and a second for every 50 kB.
    let limit = Duration::from_secs(60 + bytes.len() as u64 / 50_000);
    let mut request = transport
        .client()
        .post(transport.entry_url())
        .query(&query)
        .timeout(limit)
        .multipart(form);
    if let Some(token) = syno_token {
        request = request.header("X-SYNO-TOKEN", token);
    }

    let response = request
        .send()
        .await
        .map_err(|e| crate::transport::network_error("upload request failed", e))?;
    let body = response
        .text()
        .await
        .map_err(|e| crate::transport::network_error("reading upload response body failed", e))?;
    decode_fs_write_success(&body)?;
    if upload_was_skipped(&body) {
        return Err(CoreError::UnexpectedResponse {
            message: format!(
                "upload skipped: {filename} already exists in {dest_folder_path}; nothing was stored"
            ),
        });
    }
    Ok(())
}

/// Whether a success envelope says DSM skipped the file (`data.blSkip`),
/// which `overwrite=false` does for a name that already exists.
///
/// The real NAS answers `{"data":{"blSkip":true,"file":"<name>","pid":4632,
/// "progress":1},"success":true}` for a skip and `"blSkip":false` for a stored
/// file (seen 2026-12-31). The flag is still read leniently: a JSON `true`, the number `1`, or the strings `"1"`, `"true"`
/// and `"yes"` (any case) all count as a skip. Anything else is not a skip.
fn upload_was_skipped(body: &str) -> bool {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(body) else {
        return false;
    };
    match value.get("data").and_then(|d| d.get("blSkip")) {
        Some(serde_json::Value::Bool(b)) => *b,
        Some(serde_json::Value::Number(n)) => n.as_i64() == Some(1) || n.as_u64() == Some(1),
        Some(serde_json::Value::String(s)) => {
            let s = s.trim();
            s == "1" || s.eq_ignore_ascii_case("true") || s.eq_ignore_ascii_case("yes")
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use models::Connection;

    fn conn(host: &str) -> Connection {
        Connection {
            host: host.to_string(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        }
    }

    #[tokio::test]
    async fn upload_sends_synotoken_in_query_and_overwrite_false_with_file_last() {
        let mut server = mockito::Server::new_async().await;
        let mock = server
            .mock("POST", "/webapi/entry.cgi")
            // SynoToken MUST be in the query string (not only the header).
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("SynoToken".into(), "TK".into()),
                mockito::Matcher::UrlEncoded("_sid".into(), "SID".into()),
            ]))
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::Regex(r#"name="api"[\s\S]*SYNO.FileStation.Upload"#.into()),
                mockito::Matcher::Regex(r#"name="overwrite"\r\n\r\nfalse"#.into()),
                mockito::Matcher::Regex(r#"name="create_parents"\r\n\r\ntrue"#.into()),
                // The file part carries the filename and comes AFTER the
                // overwrite text field: file part is last.
                mockito::Matcher::Regex(r#"name="overwrite"[\s\S]*filename="edited.jpg""#.into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let transport = Transport::new(&conn(&server.url())).expect("transport builds");
        upload_file(
            &transport,
            "SID",
            Some("TK"),
            "/home/Photos/Edited",
            "edited.jpg",
            b"FAKEJPEGBYTES",
        )
        .await
        .expect("upload should succeed");
        mock.assert_async().await;
    }

    /// R1-8: with `overwrite=false`, DSM skips a name that already exists and
    /// still answers `success:true`, flagging it with `data.blSkip`. A skip
    /// means nothing was stored, so it must be an error. The body is the
    /// real NAS's own answer, with another file name.
    #[tokio::test]
    async fn upload_skipped_for_an_existing_name_is_an_error() {
        let mut server = mockito::Server::new_async().await;
        server
            .mock("POST", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(
                r#"{"data":{"blSkip":true,"file":"edited.jpg","pid":4632,"progress":1},"success":true}"#,
            )
            .create_async()
            .await;

        let transport = Transport::new(&conn(&server.url())).expect("transport builds");
        let result = upload_file(
            &transport,
            "SID",
            Some("TK"),
            "/home/Photos/Edited",
            "edited.jpg",
            b"x",
        )
        .await;
        match result {
            Err(CoreError::UnexpectedResponse { message }) => {
                assert!(message.contains("edited.jpg"), "{message}");
            }
            other => panic!("a skipped upload stored nothing, got {other:?}"),
        }
    }

    /// VF-3: DSM replies are loose about booleans, so `blSkip` may come back
    /// as a number or a string. Every obvious true encoding is a skip, and
    /// every false one (or an unknown value) is not.
    #[test]
    fn upload_skip_flag_accepts_number_and_string_encodings() {
        for flag in ["true", "1", r#""1""#, r#""true""#, r#""TRUE""#, r#""yes""#] {
            let body = format!(r#"{{"success":true,"data":{{"blSkip":{flag}}}}}"#);
            assert!(
                upload_was_skipped(&body),
                "blSkip {flag} must read as skipped"
            );
        }
        for flag in [
            "false",
            "0",
            r#""0""#,
            r#""false""#,
            r#""""#,
            "null",
            "2",
            r#""x""#,
        ] {
            let body = format!(r#"{{"success":true,"data":{{"blSkip":{flag}}}}}"#);
            assert!(
                !upload_was_skipped(&body),
                "blSkip {flag} must not read as skipped"
            );
        }
        assert!(!upload_was_skipped(r#"{"success":true}"#));
        assert!(!upload_was_skipped("not json"));
    }

    /// `blSkip:false` is an ordinary success.
    #[tokio::test]
    async fn upload_with_bl_skip_false_is_success() {
        let mut server = mockito::Server::new_async().await;
        server
            .mock("POST", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"data":{"blSkip":false,"file":"edited.jpg","pid":4632,"progress":1},"success":true}"#)
            .create_async()
            .await;
        let transport = Transport::new(&conn(&server.url())).expect("transport builds");
        upload_file(
            &transport,
            "SID",
            Some("TK"),
            "/home/Photos/Edited",
            "edited.jpg",
            b"x",
        )
        .await
        .expect("not skipped");
    }

    #[tokio::test]
    async fn upload_maps_error_envelope_to_core_error() {
        let mut server = mockito::Server::new_async().await;
        server
            .mock("POST", "/webapi/entry.cgi")
            // The auth params ride in the query string; without a query matcher
            // mockito's default rejects any request that carries one.
            .match_query(mockito::Matcher::Any)
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.Upload".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":false,"error":{"code":400}}"#)
            .create_async()
            .await;

        let transport = Transport::new(&conn(&server.url())).expect("transport builds");
        let err = upload_file(
            &transport,
            "SID",
            Some("TK"),
            "/home/Photos/Edited",
            "edited.jpg",
            b"x",
        )
        .await
        .unwrap_err();
        // REV-F2: File Station 400 is "invalid parameter", a file error, not
        // a login failure.
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "got {err:?}"
        );
    }

    #[tokio::test]
    async fn upload_without_token_omits_synotoken_query() {
        let mut server = mockito::Server::new_async().await;
        // No SynoToken query param is present when the token is None.
        let mock = server
            .mock("POST", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .match_request(|req| !req.path_and_query().contains("SynoToken"))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let transport = Transport::new(&conn(&server.url())).expect("transport builds");
        upload_file(
            &transport,
            "SID",
            None,
            "/home/Photos/Edited",
            "edited.jpg",
            b"x",
        )
        .await
        .expect("upload should succeed without a token");
        mock.assert_async().await;
    }
}
