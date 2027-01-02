//! R1-9: the recycle path guard decides what may reach File Station Delete,
//! which is unrecoverable. It must refuse when in doubt. Every network call
//! here goes to a localhost mock server, and every destructive call is a mock
//! with `expect(0)` that fails the test if it is reached.

mod common;

use common::{bin_page, bin_thumbnail, name_page, restore_of, TOKEN};
use mockito::Matcher;
use models::CoreError;
use synology_api::recycle::{
    delete_recycle_item_with_polling, ensure_recycle_photos_path, recycle_thumbnail,
    restore_recycle_item_with_polling, TaskPolling,
};
use synology_api::transport::Transport;

fn transport_for(server: &mockito::ServerGuard) -> Transport {
    Transport::new(&models::Connection {
        host: server.url(),
        verify_tls: true,
        pinned_cert_der: None,
        allow_untrusted_tls: false,
    })
    .expect("transport builds")
}

fn fast() -> TaskPolling {
    TaskPolling {
        attempts: 2,
        interval: std::time::Duration::from_millis(1),
    }
}

const ROOT: &str = "/home/#recycle/Photos";

#[test]
fn guard_refuses_ambiguous_paths() {
    for bad in [
        // a comma followed by an absolute path: a naive split on commas
        // would hand File Station a second, live path
        "/home/#recycle/Photos/a.jpg,/home/Photos/b.jpg",
        "/home/#recycle/Photos/x,/home/Photos/b.jpg",
        // backslash separators
        "/home/#recycle/Photos/x\\..\\..\\Photos\\a.jpg",
        // control characters
        "/home/#recycle/Photos/a\n.jpg",
        "/home/#recycle/Photos/a\r.jpg",
        "/home/#recycle/Photos/a\t.jpg",
        "/home/#recycle/Photos/a\u{7f}.jpg",
        // dot and slash lookalikes
        "/home/#recycle/Photos/\u{ff0e}\u{ff0e}/a.jpg",
        "/home/#recycle/Photos/\u{2024}\u{2024}/a.jpg",
        "/home/#recycle/Photos/x\u{ff0f}a.jpg",
        "/home/#recycle/Photos/x\u{2215}a.jpg",
        "/home/#recycle/Photos/x\u{2044}a.jpg",
        "/home/#recycle/Photos/a\u{3002}jpg",
        // a comma, any spaces, then an absolute path
        "/home/#recycle/Photos/a.jpg, /home/Photos/b.jpg",
        "/home/#recycle/Photos/a.jpg,\t/home/Photos/b.jpg",
        // comma lookalikes, which a server normalising text could read as ','
        "/home/#recycle/Photos/a.jpg\u{ff0c}/home/Photos/b.jpg",
        "/home/#recycle/Photos/a.jpg\u{fe50}/home/Photos/b.jpg",
        "/home/#recycle/Photos/a.jpg\u{fe10}/home/Photos/b.jpg",
        // NFKC turns these into dots
        "/home/#recycle/Photos/\u{fe30}/\u{fe30}/Photos/a.jpg",
        "/home/#recycle/Photos/\u{fe19}/a.jpg",
        // line separators and invisible characters
        "/home/#recycle/Photos/a\u{2028}.jpg",
        "/home/#recycle/Photos/a\u{2029}.jpg",
        "/home/#recycle/Photos/a\u{061c}.jpg",
        "/home/#recycle/Photos/a\u{00ad}.jpg",
        "/home/#recycle/Photos/a\u{2060}.jpg",
    ] {
        assert!(ensure_recycle_photos_path(bad).is_err(), "{bad:?}");
    }
}

#[test]
fn guard_still_accepts_ordinary_media_files() {
    for ok in [
        "/home/#recycle/Photos/a.jpg",
        "/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG",
        "/home/#recycle/Photos/dir.with.dots/..hidden.jpg",
        "/home/#recycle/Photos/\u{c5}lesund/IMG 1.HEIC",
        "/home/#recycle/Photos/clip.mov",
    ] {
        assert!(ensure_recycle_photos_path(ok).is_ok(), "{ok:?}");
    }
}

/// Real names the guard must not block: one refused path fails a whole
/// restore or empty batch. A comma is safe because the path travels as one
/// JSON string, and "is it a file" is answered by File Station before a
/// delete, not guessed from the name.
#[test]
fn guard_accepts_commas_and_names_without_an_extension() {
    for ok in [
        "/home/#recycle/Photos/Paris, France/IMG_0001.JPG",
        "/home/#recycle/Photos/Smith, John.jpg",
        "/home/#recycle/Photos/scan/README",
        "/home/#recycle/Photos/scan/.DS_Store",
    ] {
        assert!(ensure_recycle_photos_path(ok).is_ok(), "{ok:?}");
    }
}

#[test]
fn guard_names_the_real_reason_for_a_refused_character() {
    let err = ensure_recycle_photos_path("/home/#recycle/Photos/a\n.jpg").unwrap_err();
    let text = format!("{err}");
    assert!(!text.contains("outside"), "{text}");
    assert!(text.contains("character"), "{text}");
}

async fn delete_trap(server: &mut mockito::ServerGuard) -> mockito::Mock {
    server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Any)
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .expect(0)
        .create_async()
        .await
}

async fn list_parent(
    server: &mut mockito::ServerGuard,
    folder: &str,
    files: &str,
) -> mockito::Mock {
    server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(bin_page(folder, 0))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(format!(
            r#"{{"success":true,"data":{{"files":[{files}]}}}}"#
        ))
        .create_async()
        .await
}

/// A bare recycle subfolder such as `iPhone` passes the string guard (a name
/// without an extension is allowed), so it is the File Station listing that
/// says it is a folder and refuses the delete. The parent listing is mocked:
/// an unmocked one fails on its own and would hide whether the folder check
/// works at all.
#[tokio::test]
async fn delete_refuses_a_bare_recycle_folder_without_any_write() {
    let mut server = mockito::Server::new_async().await;
    let _parent = list_parent(
        &mut server,
        ROOT,
        r#"{"isdir":true,"name":"iPhone","path":"/home/#recycle/Photos/iPhone"}"#,
    )
    .await;
    let trap = delete_trap(&mut server).await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/iPhone",
        fast(),
    )
    .await;
    match &result {
        Err(CoreError::UnexpectedResponse { message }) => {
            assert!(message.contains("it is a folder"), "{message}")
        }
        other => panic!("a bare folder must be refused as a folder, got {other:?}"),
    }
    trap.assert_async().await;
}

/// A folder whose name looks like a file name passes the string guard, so
/// delete must confirm with File Station that the entry is a file.
#[tokio::test]
async fn delete_refuses_a_folder_whose_name_looks_like_a_file() {
    let mut server = mockito::Server::new_async().await;
    let _parent = list_parent(
        &mut server,
        ROOT,
        r#"{"isdir":true,"name":"2016.09","path":"/home/#recycle/Photos/2016.09"}"#,
    )
    .await;
    let trap = delete_trap(&mut server).await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/2016.09",
        fast(),
    )
    .await;
    assert!(
        matches!(result, Err(CoreError::UnexpectedResponse { .. })),
        "got {result:?}"
    );
    _parent.assert_async().await;
    trap.assert_async().await;
}

/// An entry File Station does not list is not provably a file. Refuse.
#[tokio::test]
async fn delete_refuses_an_entry_it_cannot_find() {
    let mut server = mockito::Server::new_async().await;
    let _parent = list_parent(
        &mut server,
        ROOT,
        r#"{"isdir":false,"name":"other.jpg","path":"/home/#recycle/Photos/other.jpg"}"#,
    )
    .await;
    let trap = delete_trap(&mut server).await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        fast(),
    )
    .await;
    assert!(result.is_err(), "got {result:?}");
    _parent.assert_async().await;
    trap.assert_async().await;
}

#[tokio::test]
async fn restore_sends_a_path_with_a_comma_as_one_json_element() {
    let mut server = mockito::Server::new_async().await;
    let _any_list = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(Matcher::AnyOf(vec![
            name_page("/home/Photos/Paris, France", 0),
            name_page("/home/#recycle/Photos/Paris, France", 0),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":true,"data":{"files":[]}}"#)
        .create_async()
        .await;
    let path = "/home/#recycle/Photos/Paris, France/a.jpg";
    let mv = server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_body(restore_of(
            "a.jpg",
            "/home/#recycle/Photos/Paris, France",
            "/home/Photos/Paris, France",
        ))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .expect(1)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = restore_recycle_item_with_polling(&t, "SID", Some(TOKEN), path, fast()).await;
    assert!(result.is_ok(), "got {result:?}");
    mv.assert_async().await;
}

#[tokio::test]
async fn recycle_thumbnail_refuses_a_comma_because_its_path_is_not_json() {
    let mut server = mockito::Server::new_async().await;
    let get = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::Any)
        .expect(0)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = recycle_thumbnail(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/Paris, France/a.jpg",
        "small",
    )
    .await;
    assert!(result.is_err(), "got {result:?}");
    get.assert_async().await;
}

#[tokio::test]
async fn recycle_thumbnail_refuses_a_path_outside_the_bin() {
    let mut server = mockito::Server::new_async().await;
    let get = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::Any)
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body("LIVE-ORIGINAL")
        .expect(0)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = recycle_thumbnail(&t, "SID", Some(TOKEN), "/home/Photos/a.jpg", "small").await;
    assert!(
        matches!(result, Err(CoreError::UnexpectedResponse { .. })),
        "got {result:?}"
    );
    get.assert_async().await;
}

/// The is-a-file check must list the delete's own parent folder. Here the
/// root lists a FILE named a.jpg while the real parent lists a FOLDER of that
/// name, so a check that read the wrong folder would let the delete through.
#[tokio::test]
async fn delete_checks_the_entry_in_its_own_parent_folder() {
    let mut server = mockito::Server::new_async().await;
    let _root = list_parent(
        &mut server,
        ROOT,
        r#"{"isdir":false,"name":"a.jpg","path":"/home/#recycle/Photos/a.jpg"}"#,
    )
    .await;
    let _sub = list_parent(
        &mut server,
        "/home/#recycle/Photos/sub",
        r#"{"isdir":true,"name":"a.jpg","path":"/home/#recycle/Photos/sub/a.jpg"}"#,
    )
    .await;
    let trap = delete_trap(&mut server).await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/sub/a.jpg",
        fast(),
    )
    .await;
    assert!(
        matches!(&result, Err(CoreError::UnexpectedResponse { message }) if message.contains("folder")),
        "got {result:?}"
    );
    trap.assert_async().await;
}

/// A listing entry that does not say whether it is a folder is not proof of
/// a file. Refuse the delete rather than assume.
#[tokio::test]
async fn delete_refuses_an_entry_whose_listing_omits_isdir() {
    let mut server = mockito::Server::new_async().await;
    let _parent = list_parent(
        &mut server,
        ROOT,
        r#"{"name":"a.jpg","path":"/home/#recycle/Photos/a.jpg"}"#,
    )
    .await;
    let trap = delete_trap(&mut server).await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        fast(),
    )
    .await;
    assert!(result.is_err(), "got {result:?}");
    _parent.assert_async().await;
    trap.assert_async().await;
}

/// A non-2xx reply is an error, not thumbnail bytes.
#[tokio::test]
async fn recycle_thumbnail_treats_a_non_2xx_reply_as_an_error() {
    let mut server = mockito::Server::new_async().await;
    let _get = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(bin_thumbnail("/home/#recycle/Photos/a.jpg"))
        .with_status(503)
        .with_header("content-type", "text/plain")
        .with_body("Service Unavailable")
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = recycle_thumbnail(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        "small",
    )
    .await;
    assert!(result.is_err(), "got {result:?}");
    _get.assert_async().await;
}
