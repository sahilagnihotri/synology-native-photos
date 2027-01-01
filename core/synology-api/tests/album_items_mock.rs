mod common;

use common::{page, ITEM_ADDITIONAL};
use mockito::Matcher;
use models::{Connection, MediaKind, Space};
use synology_api::browse::list_album_items;
use synology_api::transport::Transport;

fn album_page(api: &str, album_id: &str, page_of: (&str, &str)) -> Matcher {
    page(
        (api, "4", "list"),
        page_of,
        ITEM_ADDITIONAL,
        &[("album_id", album_id)],
    )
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

// Item shape taken from a real DS925+ `Browse.Item list` response (v4, Personal
// space). The probed account has no albums, and `album_id` only narrows the
// same API, so an album page carries the same element shape.
const REAL_SHAPE_PAGE: &str = r#"{"success":true,"data":{"list":[
 {"id":1001,"filename":"IMG_0001.HEIC","filesize":2000000,"time":1700000000,
  "indexed_time":1700000100000,"owner_user_id":1,"folder_id":12,"type":"photo",
  "additional":{"resolution":{"width":3024,"height":3024},
   "thumbnail":{"m":"ready","xl":"ready","preview":"broken","sm":"ready",
                "cache_key":"5001_1700000200","unit_id":5001},
   "orientation":1,"orientation_original":1}}
]}}"#;

#[tokio::test]
async fn list_album_items_sends_album_id_paging_and_token() {
    let mut server = mockito::Server::new_async().await;
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(album_page("SYNO.Foto.Browse.Item", "4242", ("50", "25")))
        .match_header("X-SYNO-TOKEN", "TOK")
        .with_status(200)
        .with_body(REAL_SHAPE_PAGE)
        .create_async()
        .await;
    let t = transport_for(&server);
    let assets = list_album_items(&t, "SID", Space::Personal, 4242, 50, 25, 4, Some("TOK"))
        .await
        .expect("album items ok");
    m.assert_async().await;
    assert_eq!(assets.len(), 1);
    let a = &assets[0];
    assert_eq!(a.id, 1001);
    assert_eq!(a.unit_id, 5001);
    assert_eq!(a.cache_key, "5001_1700000200");
    assert_eq!(a.filename, "IMG_0001.HEIC");
    assert_eq!(a.media_kind, MediaKind::Photo);
    assert_eq!(a.width, Some(3024));
    assert_eq!(a.space, Space::Personal);
}

#[tokio::test]
async fn list_album_items_empty_album_is_empty_vec() {
    let mut server = mockito::Server::new_async().await;
    let _m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(album_page("SYNO.Foto.Browse.Item", "7", ("0", "100")))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"list":[]}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let assets = list_album_items(&t, "SID", Space::Personal, 7, 0, 100, 4, None)
        .await
        .expect("empty ok");
    assert!(assets.is_empty());
}

#[tokio::test]
async fn list_album_items_uses_team_api_for_shared_space() {
    let mut server = mockito::Server::new_async().await;
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(album_page("SYNO.FotoTeam.Browse.Item", "1", ("0", "10")))
        .with_status(200)
        .with_body(REAL_SHAPE_PAGE)
        .create_async()
        .await;
    let t = transport_for(&server);
    let assets = list_album_items(&t, "SID", Space::Shared, 1, 0, 10, 4, None)
        .await
        .expect("team ok");
    m.assert_async().await;
    assert_eq!(assets[0].space, Space::Shared);
}

// Real NAS answered album_id=<nonexistent> with {"error":{"code":609}}.
#[tokio::test]
async fn list_album_items_missing_album_fails_closed() {
    let mut server = mockito::Server::new_async().await;
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(album_page("SYNO.Foto.Browse.Item", "999999", ("0", "10")))
        .with_status(200)
        .with_body(r#"{"error":{"code":609},"success":false}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let res = list_album_items(&t, "SID", Space::Personal, 999999, 0, 10, 4, None).await;
    m.assert_async().await;
    assert!(res.is_err(), "success:false must be an error, got {res:?}");
}
