mod common;

use common::exactly;
use mockito::Matcher;
use models::{Connection, CoreError, Space};
use synology_api::download::download_original;
use synology_api::transport::Transport;

fn original(api: &str, unit_id: &str, cache_key: &str) -> Matcher {
    exactly(&[
        ("api", api),
        ("version", "2"),
        ("method", "download"),
        ("unit_id", unit_id),
        ("cache_key", cache_key),
        ("_sid", "SID"),
    ])
}

fn transport_for(server: &mockito::ServerGuard) -> Transport {
    Transport::new(&Connection {
        host: server.url(),
        verify_tls: true,
        pinned_cert_der: None,
        allow_untrusted_tls: false,
    })
    .expect("transport builds")
}

/// The whole answer in memory, which only a test should want.
async fn download(
    t: &Transport,
    sid: &str,
    space: Space,
    unit_id: i64,
    cache_key: &str,
    version: u32,
    token: Option<&str>,
) -> Result<Vec<u8>, CoreError> {
    let mut bytes = Vec::new();
    download_original(
        t, sid, space, unit_id, cache_key, version, token, &mut bytes,
    )
    .await?;
    Ok(bytes)
}

// NOTE: mocked path is `/webapi/entry.cgi`, matching the verified fact in
// documentation/phase0-probe-results.md and transport.rs's `entry_url()` -
// NOT the `/photo/webapi/entry.cgi` path from the original task brief
// snippet, which predates that verification.

#[tokio::test]
async fn download_returns_original_bytes() {
    let mut server = mockito::Server::new_async().await;
    let payload = b"ORIGINAL-FILE-BYTES".to_vec();
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
        .with_status(200)
        .with_header("content-type", "application/octet-stream")
        .with_body(payload.clone())
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = download(&t, "SID", Space::Personal, 101, "CK101", 2, None)
        .await
        .expect("download ok");
    assert_eq!(bytes, payload);
}

#[tokio::test]
async fn download_shared_uses_fototeam_namespace() {
    let mut server = mockito::Server::new_async().await;
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(original("SYNO.FotoTeam.Download", "[7]", "CK7"))
        .with_status(200)
        .with_header("content-type", "application/octet-stream")
        .with_body(b"X")
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = download(&t, "SID", Space::Shared, 7, "CK7", 2, None)
        .await
        .expect("download ok");
    assert_eq!(bytes, b"X".to_vec());
}

#[tokio::test]
async fn download_json_error_maps_to_core_error() {
    let mut server = mockito::Server::new_async().await;
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":false,"error":{"code":401}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = download(&t, "SID", Space::Personal, 101, "CK101", 2, None)
        .await
        .unwrap_err();
    m.assert_async().await;
    assert!(matches!(err, models::CoreError::Auth { .. }), "got {err:?}");
}

#[tokio::test]
async fn download_sends_unit_id_and_cache_key_params() {
    let mut server = mockito::Server::new_async().await;
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
        .with_status(200)
        .with_header("content-type", "application/octet-stream")
        .with_body(b"BYTES")
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = download(&t, "SID", Space::Personal, 101, "CK101", 2, None)
        .await
        .expect("download ok");
    assert_eq!(bytes, b"BYTES".to_vec());
}

#[tokio::test]
async fn download_sends_syno_token_header_when_present() {
    let mut server = mockito::Server::new_async().await;
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", "TOK123")
        .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
        .with_status(200)
        .with_header("content-type", "application/octet-stream")
        .with_body(b"BYTES")
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = download(&t, "SID", Space::Personal, 101, "CK101", 2, Some("TOK123"))
        .await
        .expect("download ok with token header");
    assert_eq!(bytes, b"BYTES".to_vec());
    _m.assert_async().await;
}

#[tokio::test]
async fn download_omits_syno_token_header_when_absent() {
    let mut server = mockito::Server::new_async().await;
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", Matcher::Missing)
        .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
        .with_status(200)
        .with_header("content-type", "application/octet-stream")
        .with_body(b"BYTES")
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = download(&t, "SID", Space::Personal, 101, "CK101", 2, None)
        .await
        .expect("download ok without token header");
    assert_eq!(bytes, b"BYTES".to_vec());
    _m.assert_async().await;
}

/// R1-7: a proxy or a restarting DSM answering 503 with a text/plain body
/// must never come back as the original's bytes. The editor would otherwise
/// duplicate and upload "Service Unavailable" as the edited copy.
#[tokio::test]
async fn download_non_2xx_text_body_is_an_error_not_file_bytes() {
    for (status, body) in [
        (503, "Service Unavailable"),
        (502, "Bad Gateway"),
        (404, "nope"),
    ] {
        let mut server = mockito::Server::new_async().await;
        let m = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
            .with_status(status)
            .with_header("content-type", "text/plain")
            .with_body(body)
            .create_async()
            .await;
        let t = transport_for(&server);
        let result = download(&t, "SID", Space::Personal, 101, "CK101", 2, None).await;
        m.assert_async().await;
        assert!(
            result.is_err(),
            "HTTP {status} must be an error, got Ok({:?})",
            result.map(|b| String::from_utf8_lossy(&b).into_owned())
        );
    }
}

/// A non-2xx reply that still carries a DSM JSON error envelope keeps its
/// specific mapping (here 400, bad credentials, which maps to Auth).
#[tokio::test]
async fn download_non_2xx_json_envelope_keeps_its_error_mapping() {
    let mut server = mockito::Server::new_async().await;
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
        .with_status(500)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":false,"error":{"code":400}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = download(&t, "SID", Space::Personal, 101, "CK101", 2, None)
        .await
        .unwrap_err();
    m.assert_async().await;
    assert!(matches!(err, models::CoreError::Auth { .. }), "got {err:?}");
}

const SHORT: std::time::Duration = std::time::Duration::from_secs(1);
const HEAD_OF_600: &str = "HTTP/1.1 200 OK\r\nContent-Length: 600\r\n\r\n";

/// A server for one request that sends each piece after its pause, and a
/// transport whose ordinary requests may take `SHORT`.
fn slow_server(pieces: Vec<(std::time::Duration, String)>) -> Transport {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let host = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let _ = stream.read(&mut [0; 65536]).unwrap();
        for (pause, piece) in pieces {
            std::thread::sleep(pause);
            // The client may have given up already.
            let _ = stream.write_all(piece.as_bytes());
        }
        let _ = stream.shutdown(std::net::Shutdown::Write);
        // Closing with a part of the request unread would reset the connection,
        // and the answer would be lost.
        while stream.read(&mut [0; 65536]).is_ok_and(|n| n > 0) {}
    });
    let connection = Connection {
        host,
        verify_tls: true,
        pinned_cert_der: None,
        allow_untrusted_tls: false,
    };
    Transport::with_timeout(&connection, SHORT).unwrap()
}

/// The time limit of an ordinary request made every original fail that took
/// longer than that, however steadily it came in.
#[tokio::test]
async fn a_download_may_take_longer_than_an_ordinary_request() {
    let pause = SHORT * 3 / 10;
    let mut pieces = vec![(pause, HEAD_OF_600.to_string())];
    pieces.extend((0..6).map(|_| (pause, "x".repeat(100))));
    let t = slow_server(pieces);
    let bytes = download(&t, "SID", Space::Personal, 1, "CK", 2, None)
        .await
        .expect("a steady download is not cut off");
    assert_eq!(bytes.len(), 600);
}

#[tokio::test]
async fn a_download_that_goes_silent_fails() {
    let (none, long) = (std::time::Duration::ZERO, SHORT * 3);
    let half = "x".repeat(300);
    // Silent before the answer, and in the middle of the file.
    for pieces in [
        vec![(long, HEAD_OF_600.to_string())],
        vec![
            (none, HEAD_OF_600.to_string() + &half),
            (long, half.clone()),
        ],
    ] {
        let t = slow_server(pieces);
        let answer = download(&t, "SID", Space::Personal, 1, "CK", 2, None);
        let err = tokio::time::timeout(SHORT * 2, answer)
            .await
            .expect("gives up in time")
            .unwrap_err();
        assert!(matches!(err, CoreError::Network { .. }), "got {err:?}");
    }
}

#[tokio::test]
async fn an_error_answer_is_never_written_as_the_file() {
    for (content_type, body) in [
        ("text/plain", r#"{"success":false,"error":{"code":119}}"#),
        (
            "application/octet-stream",
            r#"{"success":false,"error":{"code":119}}"#,
        ),
        ("Text/HTML", "<p>Service Unavailable"),
        ("application/octet-stream", "<!DOCTYPE html><p>Sorry"),
        ("application/octet-stream", ""),
    ] {
        let mut server = mockito::Server::new_async().await;
        let m = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(original("SYNO.Foto.Download", "[101]", "CK101"))
            .with_header("content-type", content_type)
            .with_body(body)
            .create_async()
            .await;
        let mut written = Vec::new();
        let t = transport_for(&server);
        let err = download_original(
            &t,
            "SID",
            Space::Personal,
            101,
            "CK101",
            2,
            None,
            &mut written,
        )
        .await
        .expect_err(content_type);
        m.assert_async().await;
        assert!(written.is_empty(), "{content_type}: wrote {written:?}");
        assert_eq!(
            matches!(err, CoreError::Auth { .. }),
            body.starts_with('{'),
            "{content_type}: {err:?}"
        );
    }
}

/// Downloads from a server that sends `answer` and closes the connection.
async fn download_answer(answer: String) -> (Result<(), CoreError>, usize) {
    let t = slow_server(vec![(std::time::Duration::ZERO, answer)]);
    let mut written = Vec::new();
    let result =
        download_original(&t, "SID", Space::Personal, 1, "CK", 2, None, &mut written).await;
    (result, written.len())
}

/// Plain http without a length and without chunks: the file just stops, whether
/// it is whole or cut off.
#[tokio::test]
async fn a_download_over_http_whose_end_is_unknown_is_refused() {
    let body = "x".repeat(5000);
    for head in ["HTTP/1.1 200 OK\r\n", "HTTP/1.0 200 OK\r\n"] {
        let (result, written) =
            download_answer(format!("{head}Connection: close\r\n\r\n{body}")).await;
        assert!(
            matches!(&result, Err(CoreError::UnexpectedResponse { message }) if message.contains("https")),
            "{head}: got {result:?}"
        );
        assert_eq!(written, 0, "{head}");
    }
}

#[tokio::test]
async fn a_download_over_http_with_a_length_or_chunks_is_whole_or_an_error() {
    let body = "x".repeat(5000);
    let length = |n: usize| format!("HTTP/1.1 200 OK\r\nContent-Length: {n}\r\n\r\n{body}");
    let chunked = |end: &str| {
        format!("HTTP/1.1 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n1388\r\n{body}\r\n{end}")
    };
    for answer in [length(5000), chunked("0\r\n\r\n")] {
        let (result, written) = download_answer(answer).await;
        result.expect("a whole file");
        assert_eq!(written, 5000);
    }
    for answer in [length(5001), chunked("")] {
        let (result, _) = download_answer(answer).await;
        assert!(
            matches!(result, Err(CoreError::Network { .. })),
            "a cut off file: got {result:?}"
        );
    }
}

/// An error of the NAS keeps its meaning, however its end is marked.
#[tokio::test]
async fn an_error_answer_over_http_without_a_length_keeps_its_error_mapping() {
    let (result, written) = download_answer(
        "HTTP/1.1 200 OK\r\n\r\n{\"success\":false,\"error\":{\"code\":119}}".into(),
    )
    .await;
    assert!(
        matches!(result, Err(CoreError::Auth { .. })),
        "got {result:?}"
    );
    assert_eq!(written, 0);
}

/// The same limit cut off the upload of an edited copy.
#[tokio::test]
async fn an_upload_may_take_longer_than_an_ordinary_request() {
    let body = r#"{"success":true,"data":{"blSkip":false}}"#;
    let answer = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    let t = slow_server(vec![(SHORT * 3 / 2, answer)]);
    synology_api::upload::upload_file(&t, "SID", None, "/home/Photos", "a.jpg", b"JPEG")
        .await
        .expect("a slow upload is not cut off");
}
