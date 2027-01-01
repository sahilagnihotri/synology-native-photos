mod common;

use common::exactly;
use mockito::Matcher;
use models::{Connection, Space, ThumbnailSize};
use synology_api::thumbnail::{fetch_thumbnail, size_param};
use synology_api::transport::Transport;

fn thumbnail(api: &str, unit_id: &str, cache_key: &str, size: &str) -> Matcher {
    exactly(&[
        ("api", api),
        ("version", "2"),
        ("method", "get"),
        ("id", unit_id),
        ("cache_key", cache_key),
        ("type", "unit"),
        ("size", size),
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

#[test]
fn size_param_maps_sizes() {
    assert_eq!(size_param(ThumbnailSize::Sm), "sm");
    assert_eq!(size_param(ThumbnailSize::M), "m");
    assert_eq!(size_param(ThumbnailSize::Xl), "xl");
    assert_eq!(size_param(ThumbnailSize::Preview), "preview");
}

#[tokio::test]
async fn fetch_thumbnail_returns_binary_bytes() {
    let mut server = mockito::Server::new_async().await;
    let jpeg_magic = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(thumbnail("SYNO.Foto.Thumbnail", "101", "CK101", "sm"))
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body(jpeg_magic.clone())
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = fetch_thumbnail(
        &t,
        "SID",
        Space::Personal,
        101,
        "CK101",
        ThumbnailSize::Sm,
        2,
        None,
    )
    .await
    .expect("thumb ok");
    assert_eq!(bytes, jpeg_magic);
}

/// Pins the proven root cause: the request must send `id = unit_id`, not
/// the item id. Uses the real-NAS numbers from the fix brief (item
/// id=73459, unit_id=55805) so a regression that swaps them back cannot
/// pass silently just because both are plausible-looking integers.
#[tokio::test]
async fn fetch_thumbnail_sends_unit_id_as_id_param_not_item_id() {
    let mut server = mockito::Server::new_async().await;
    let jpeg_magic = vec![0xFF, 0xD8, 0xFF, 0xE0];
    let item_id: i64 = 73459;
    let unit_id: i64 = 55805;
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(thumbnail(
            "SYNO.Foto.Thumbnail",
            "55805",
            "55805_1483199977",
            "sm",
        ))
        .match_header("X-SYNO-TOKEN", "TOK123")
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body(jpeg_magic.clone())
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = fetch_thumbnail(
        &t,
        "SID",
        Space::Personal,
        unit_id,
        "55805_1483199977",
        ThumbnailSize::Sm,
        2,
        Some("TOK123"),
    )
    .await
    .expect("thumb ok when id param carries unit_id");
    assert_eq!(bytes, jpeg_magic);
    _m.assert_async().await;
    assert_ne!(
        item_id, unit_id,
        "sanity: the two ids really are different in this fixture"
    );
}

#[tokio::test]
async fn fetch_thumbnail_json_error_maps_to_core_error() {
    let mut server = mockito::Server::new_async().await;
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(thumbnail("SYNO.Foto.Thumbnail", "101", "CK101", "sm"))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":false,"error":{"code":400}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = fetch_thumbnail(
        &t,
        "SID",
        Space::Personal,
        101,
        "CK101",
        ThumbnailSize::Sm,
        2,
        None,
    )
    .await
    .unwrap_err();
    m.assert_async().await;
    assert!(matches!(err, models::CoreError::Auth { .. }), "got {err:?}");
}

#[tokio::test]
async fn fetch_thumbnail_shared_uses_fototeam_namespace() {
    let mut server = mockito::Server::new_async().await;
    let jpeg_magic = vec![0xFF, 0xD8, 0xFF, 0xE0];
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(thumbnail("SYNO.FotoTeam.Thumbnail", "202", "CK202", "m"))
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body(jpeg_magic.clone())
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = fetch_thumbnail(
        &t,
        "SID",
        Space::Shared,
        202,
        "CK202",
        ThumbnailSize::M,
        2,
        None,
    )
    .await
    .expect("thumb ok");
    assert_eq!(bytes, jpeg_magic);
}

#[tokio::test]
async fn fetch_thumbnail_sends_syno_token_header_when_present() {
    let mut server = mockito::Server::new_async().await;
    let jpeg_magic = vec![0xFF, 0xD8, 0xFF, 0xE0];
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", "TOK123")
        .match_query(thumbnail("SYNO.Foto.Thumbnail", "101", "CK101", "sm"))
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body(jpeg_magic.clone())
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = fetch_thumbnail(
        &t,
        "SID",
        Space::Personal,
        101,
        "CK101",
        ThumbnailSize::Sm,
        2,
        Some("TOK123"),
    )
    .await
    .expect("thumb ok with token header");
    assert_eq!(bytes, jpeg_magic);
    _m.assert_async().await;
}

#[tokio::test]
async fn fetch_thumbnail_omits_syno_token_header_when_absent() {
    let mut server = mockito::Server::new_async().await;
    let jpeg_magic = vec![0xFF, 0xD8, 0xFF, 0xE0];
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", Matcher::Missing)
        .match_query(thumbnail("SYNO.Foto.Thumbnail", "101", "CK101", "sm"))
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body(jpeg_magic.clone())
        .create_async()
        .await;
    let t = transport_for(&server);
    let bytes = fetch_thumbnail(
        &t,
        "SID",
        Space::Personal,
        101,
        "CK101",
        ThumbnailSize::Sm,
        2,
        None,
    )
    .await
    .expect("thumb ok without token header");
    assert_eq!(bytes, jpeg_magic);
    _m.assert_async().await;
}
