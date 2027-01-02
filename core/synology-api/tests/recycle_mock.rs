use mockito::Matcher;
use models::{CoreError, RecycleBinStatus};
use synology_api::recycle::{
    delete_recycle_item, delete_recycle_item_with_polling, list_recycle_photos, recycle_bin_status,
    recycle_thumbnail, restore_recycle_item, restore_recycle_item_with_polling, trigger_reindex,
    walk_recycle_photos, TaskPolling,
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

// A File Station folder listing is a GET (like browse), so these mocks match
// on the query string. The mutating calls (CopyMove/Delete/reindex) POST a
// form body, so those match on body via UrlEncoded (which decodes for us, so a
// path's slashes/`#` never have to be matched in their percent-encoded form).

// --- list_recycle_photos ------------------------------------------------

/// Mock a `SYNO.FileStation.List` for one `folder_path`, returning `body`.
fn mock_list_folder(
    server: &mut mockito::ServerGuard,
    folder_path: &str,
    body: &str,
) -> mockito::Mock {
    server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("method".into(), "list".into()),
            Matcher::UrlEncoded("folder_path".into(), folder_path.into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(body)
        .create()
}

#[tokio::test]
async fn list_recycle_photos_walks_recursively_and_sorts_newest_first() {
    let mut server = mockito::Server::new_async().await;
    // Root holds one subfolder; the header must ride on the read call too.
    let _root = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", "TOK")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("folder_path".into(), "/home/#recycle/Photos".into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(
            r#"{"success":true,"data":{"files":[
                {"isdir":true,"name":"iPhone","path":"/home/#recycle/Photos/iPhone"}
            ]}}"#,
        )
        .create_async()
        .await;
    let _sub = mock_list_folder(
        &mut server,
        "/home/#recycle/Photos/iPhone",
        r#"{"success":true,"data":{"files":[
            {"isdir":false,"name":"IMG_1.JPG","path":"/home/#recycle/Photos/iPhone/IMG_1.JPG","additional":{"size":100,"time":{"mtime":1600000000}}},
            {"isdir":false,"name":"VID_1.MOV","path":"/home/#recycle/Photos/iPhone/VID_1.MOV","additional":{"size":200,"time":{"mtime":1600000100}}}
        ]}}"#,
    );

    let t = transport_for(&server);
    let items = list_recycle_photos(&t, "SID", Some("TOK"), 0, 50)
        .await
        .expect("list ok");

    assert_eq!(
        items.len(),
        2,
        "both files collected across the recursive walk"
    );
    // Newest deletion (higher mtime) first.
    assert_eq!(items[0].filename, "VID_1.MOV");
    assert_eq!(items[0].deleted_at, 1_600_000_100);
    assert_eq!(items[0].file_size, 200);
    assert_eq!(items[0].media_kind, models::MediaKind::Video);
    assert_eq!(
        items[0].recycle_path,
        "/home/#recycle/Photos/iPhone/VID_1.MOV"
    );
    assert_eq!(items[1].filename, "IMG_1.JPG");
    assert_eq!(items[1].media_kind, models::MediaKind::Photo);
}

#[tokio::test]
async fn list_recycle_photos_applies_offset_and_limit() {
    let mut server = mockito::Server::new_async().await;
    let _root = mock_list_folder(
        &mut server,
        "/home/#recycle/Photos",
        r#"{"success":true,"data":{"files":[
            {"isdir":false,"name":"A.JPG","path":"/home/#recycle/Photos/A.JPG","additional":{"size":1,"time":{"mtime":300}}},
            {"isdir":false,"name":"B.JPG","path":"/home/#recycle/Photos/B.JPG","additional":{"size":1,"time":{"mtime":200}}},
            {"isdir":false,"name":"C.JPG","path":"/home/#recycle/Photos/C.JPG","additional":{"size":1,"time":{"mtime":100}}}
        ]}}"#,
    );

    let t = transport_for(&server);
    // Sorted newest-first is A(300), B(200), C(100); offset 1 limit 1 -> [B].
    let items = list_recycle_photos(&t, "SID", None, 1, 1)
        .await
        .expect("list ok");
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].filename, "B.JPG");
}

#[tokio::test]
async fn list_recycle_photos_returns_empty_when_root_absent() {
    let mut server = mockito::Server::new_async().await;
    // A missing recycle folder answers with a (non-auth) error; that must fold
    // into an empty listing, not an error.
    let _root = mock_list_folder(
        &mut server,
        "/home/#recycle/Photos",
        r#"{"success":false,"error":{"code":408}}"#,
    );
    let t = transport_for(&server);
    let items = list_recycle_photos(&t, "SID", None, 0, 50)
        .await
        .expect("absent root is empty, not an error");
    assert!(items.is_empty());
}

/// A failed root listing surfaces as an error, never as an empty bin: an
/// ended session (119) as `Auth`, a File Station error (400) as a file
/// error (REV-F2).
#[tokio::test]
async fn list_recycle_photos_propagates_auth_and_file_errors() {
    for (code, want_auth) in [(119, true), (400, false)] {
        let mut server = mockito::Server::new_async().await;
        let _root = mock_list_folder(
            &mut server,
            "/home/#recycle/Photos",
            &format!(r#"{{"success":false,"error":{{"code":{code}}}}}"#),
        );
        let t = transport_for(&server);
        let err = list_recycle_photos(&t, "SID", None, 0, 50)
            .await
            .unwrap_err();
        if want_auth {
            assert!(
                matches!(err, CoreError::Auth { .. }),
                "a bad session must surface, got {err:?}"
            );
        } else {
            assert!(
                matches!(err, CoreError::UnexpectedResponse { .. }),
                "code {code} must surface as a file error, got {err:?}"
            );
        }
    }
}

/// A root listing that contains one subfolder, `/home/#recycle/Photos/sub`.
const ROOT_WITH_SUBFOLDER: &str = r#"{"success":true,"data":{"files":[{"path":"/home/#recycle/Photos/sub","name":"sub","isdir":true}]}}"#;

#[tokio::test]
async fn list_recycle_photos_root_5xx_is_an_error_not_an_empty_bin() {
    let mut server = mockito::Server::new_async().await;
    let _root = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::Any)
        .with_status(503)
        .with_body("Service Unavailable")
        .create();
    let t = transport_for(&server);
    let result = list_recycle_photos(&t, "SID", None, 0, 50).await;
    assert!(
        result.is_err(),
        "a 5xx must not read as empty, got {result:?}"
    );
}

#[tokio::test]
async fn list_recycle_photos_root_network_error_is_an_error_not_an_empty_bin() {
    // Bind then drop a listener so the port is closed: connection refused.
    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let t = Transport::new(&models::Connection {
        host: format!("http://127.0.0.1:{port}"),
        verify_tls: true,
        pinned_cert_der: None,
        allow_untrusted_tls: false,
    })
    .expect("transport builds");
    let err = list_recycle_photos(&t, "SID", None, 0, 50)
        .await
        .unwrap_err();
    assert!(
        matches!(err, CoreError::Network { .. }),
        "a dropped network must surface, got {err:?}"
    );
}

#[tokio::test]
async fn list_recycle_photos_root_permission_error_propagates() {
    let mut server = mockito::Server::new_async().await;
    let _root = mock_list_folder(
        &mut server,
        "/home/#recycle/Photos",
        r#"{"success":false,"error":{"code":407}}"#,
    );
    let t = transport_for(&server);
    let result = list_recycle_photos(&t, "SID", None, 0, 50).await;
    assert!(
        result.is_err(),
        "a permission error at the root must not read as empty, got {result:?}"
    );
}

#[tokio::test]
async fn list_recycle_photos_skips_a_subfolder_that_answers_408() {
    let mut server = mockito::Server::new_async().await;
    let _root = mock_list_folder(&mut server, "/home/#recycle/Photos", ROOT_WITH_SUBFOLDER);
    let _sub = mock_list_folder(
        &mut server,
        "/home/#recycle/Photos/sub",
        r#"{"success":false,"error":{"code":408}}"#,
    );
    let t = transport_for(&server);
    let items = list_recycle_photos(&t, "SID", None, 0, 50)
        .await
        .expect("a vanished subfolder is skipped");
    assert!(items.is_empty());
}

#[tokio::test]
async fn list_recycle_photos_subfolder_network_error_propagates() {
    let mut server = mockito::Server::new_async().await;
    let _root = mock_list_folder(&mut server, "/home/#recycle/Photos", ROOT_WITH_SUBFOLDER);
    let _sub = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::UrlEncoded(
            "folder_path".into(),
            "/home/#recycle/Photos/sub".into(),
        ))
        .with_status(200)
        .with_chunked_body(|_| Err(std::io::Error::other("connection reset")))
        .create();
    let t = transport_for(&server);
    let err = list_recycle_photos(&t, "SID", None, 0, 50)
        .await
        .unwrap_err();
    assert!(
        matches!(err, CoreError::Network { .. }),
        "a network error in a subfolder must surface, got {err:?}"
    );
}

/// Same for a subfolder: only 407 and 408 are skipped there; an ended
/// session and any other File Station error stop the walk.
#[tokio::test]
async fn list_recycle_photos_subfolder_auth_and_file_errors_propagate() {
    for (code, want_auth) in [(119, true), (400, false)] {
        let mut server = mockito::Server::new_async().await;
        let _root = mock_list_folder(&mut server, "/home/#recycle/Photos", ROOT_WITH_SUBFOLDER);
        let _sub = mock_list_folder(
            &mut server,
            "/home/#recycle/Photos/sub",
            &format!(r#"{{"success":false,"error":{{"code":{code}}}}}"#),
        );
        let t = transport_for(&server);
        let err = list_recycle_photos(&t, "SID", None, 0, 50)
            .await
            .unwrap_err();
        if want_auth {
            assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
        } else {
            assert!(
                matches!(err, CoreError::UnexpectedResponse { .. }),
                "code {code}: got {err:?}"
            );
        }
    }
}

// --- restore_recycle_item -----------------------------------------------

/// Fast completion polling so the "never finishes" cases fail in milliseconds.
fn fast_polling() -> TaskPolling {
    TaskPolling {
        attempts: 3,
        interval: std::time::Duration::from_millis(1),
    }
}

/// Mock a `SYNO.FileStation.List` of `folder` holding files named `names`.
async fn mock_folder_files(
    server: &mut mockito::ServerGuard,
    folder: &str,
    names: &[&str],
) -> mockito::Mock {
    let files: Vec<String> = names
        .iter()
        .map(|n| format!(r#"{{"isdir":false,"name":"{n}","path":"{folder}/{n}"}}"#))
        .collect();
    server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("folder_path".into(), folder.into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(format!(
            r#"{{"success":true,"data":{{"files":[{}]}}}}"#,
            files.join(",")
        ))
        .create_async()
        .await
}

#[tokio::test]
async fn restore_recycle_item_moves_file_to_its_original_parent() {
    let mut server = mockito::Server::new_async().await;
    // Destination has no clash; after the move the recycle folder no longer
    // holds the file, which is what confirms the background task finished.
    let _dest = mock_folder_files(&mut server, "/home/Photos/Trip/2020/05", &["OTHER.JPG"]).await;
    let _src = mock_folder_files(&mut server, "/home/#recycle/Photos/Trip/2020/05", &[]).await;
    let _move = server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", "TOK")
        .match_body(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.CopyMove".into()),
            Matcher::UrlEncoded("method".into(), "start".into()),
            Matcher::UrlEncoded("version".into(), "3".into()),
            // Derived destination: the mirrored original parent directory.
            Matcher::UrlEncoded(
                "dest_folder_path".into(),
                "/home/Photos/Trip/2020/05".into(),
            ),
            Matcher::UrlEncoded("overwrite".into(), "false".into()),
            // Must be a MOVE, not a copy, so the file leaves #recycle.
            Matcher::UrlEncoded("remove_src".into(), "true".into()),
            Matcher::UrlEncoded(
                "path".into(),
                r#"["/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG"]"#.into(),
            ),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":true,"data":{"taskid":"FileStation_task_1"}}"#)
        .expect(1)
        .create_async()
        .await;

    let t = transport_for(&server);
    restore_recycle_item(
        &t,
        "SID",
        Some("TOK"),
        "/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG",
    )
    .await
    .expect("restore ok");
    _move.assert_async().await;
}

#[tokio::test]
async fn restore_recycle_item_refuses_when_the_destination_already_has_that_name() {
    let mut server = mockito::Server::new_async().await;
    let _dest = mock_folder_files(&mut server, "/home/Photos/iPhone", &["IMG_1.JPG"]).await;
    // overwrite=false would skip the file silently, so no move may be sent.
    let _move_trap = server
        .mock("POST", "/webapi/entry.cgi")
        .expect(0)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = restore_recycle_item_with_polling(
        &t,
        "SID",
        None,
        "/home/#recycle/Photos/iPhone/IMG_1.JPG",
        fast_polling(),
    )
    .await
    .unwrap_err();
    assert!(err.to_string().contains("already exists"), "got {err:?}");
    _move_trap.assert_async().await;
}

#[tokio::test]
async fn restore_recycle_item_reports_failure_when_the_file_never_leaves_the_recycle_bin() {
    let mut server = mockito::Server::new_async().await;
    let _dest = mock_folder_files(&mut server, "/home/Photos/iPhone", &[]).await;
    // The move is accepted, but the background task never moves the file.
    let _src = mock_folder_files(&mut server, "/home/#recycle/Photos/iPhone", &["IMG_1.JPG"]).await;
    let _move = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("SYNO.FileStation.CopyMove".into()))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .expect(1)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = restore_recycle_item_with_polling(
        &t,
        "SID",
        None,
        "/home/#recycle/Photos/iPhone/IMG_1.JPG",
        fast_polling(),
    )
    .await
    .unwrap_err();
    assert!(
        err.to_string().contains("still in the recycle bin"),
        "got {err:?}"
    );
    _move.assert_async().await;
}

#[tokio::test]
async fn restore_recycle_item_treats_a_vanished_recycle_folder_as_done() {
    let mut server = mockito::Server::new_async().await;
    let _dest = mock_folder_files(&mut server, "/home/Photos/iPhone", &[]).await;
    let _src = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::UrlEncoded(
            "folder_path".into(),
            "/home/#recycle/Photos/iPhone".into(),
        ))
        .with_status(200)
        .with_body(r#"{"success":false,"error":{"code":408}}"#)
        .create_async()
        .await;
    let _move = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("SYNO.FileStation.CopyMove".into()))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    restore_recycle_item_with_polling(
        &t,
        "SID",
        None,
        "/home/#recycle/Photos/iPhone/IMG_1.JPG",
        fast_polling(),
    )
    .await
    .expect("restore ok");
}

#[tokio::test]
async fn restore_recycle_item_fails_closed_on_a_server_error() {
    let mut server = mockito::Server::new_async().await;
    let _dest = mock_folder_files(&mut server, "/home/Photos", &[]).await;
    let _move = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("method=start".into()))
        .with_status(200)
        .with_body(r#"{"success":false,"error":{"code":400}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = restore_recycle_item(&t, "SID", None, "/home/#recycle/Photos/a.jpg")
        .await
        .unwrap_err();
    assert!(
        matches!(err, CoreError::UnexpectedResponse { .. }),
        "got {err:?}"
    );
}

#[tokio::test]
async fn restore_recycle_item_refuses_a_non_recycle_path_without_any_network_call() {
    let mut server = mockito::Server::new_async().await;
    // Any request reaching the NAS for a bogus path is a bug.
    let _trap = server
        .mock("POST", "/webapi/entry.cgi")
        .expect(0)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = restore_recycle_item(&t, "SID", None, "/home/Photos/not-in-recycle.jpg")
        .await
        .unwrap_err();
    assert!(
        matches!(err, CoreError::UnexpectedResponse { .. }),
        "got {err:?}"
    );
    _trap.assert_async().await;
}

// --- delete_recycle_item ------------------------------------------------

/// Answer exactly ONE recycle folder listing with `name` present as a file:
/// the is-a-file check that delete runs before it writes. Create it before
/// any other listing mock for the folder, so later listings (the poll that
/// confirms the file is gone) fall through to those.
async fn listed_once_before_delete(server: &mut mockito::ServerGuard, name: &str) -> mockito::Mock {
    let folder = "/home/#recycle/Photos";
    server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("folder_path".into(), folder.into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(format!(
            r#"{{"success":true,"data":{{"files":[{{"isdir":false,"name":"{name}","path":"{folder}/{name}"}}]}}}}"#
        ))
        .expect(1)
        .create_async()
        .await
}

#[tokio::test]
async fn delete_recycle_item_sends_filestation_delete() {
    let mut server = mockito::Server::new_async().await;
    let _pre = listed_once_before_delete(&mut server, "a.jpg").await;
    let _src = mock_folder_files(&mut server, "/home/#recycle/Photos", &["b.jpg"]).await;
    let _del = server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", "TOK")
        .match_body(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.Delete".into()),
            Matcher::UrlEncoded("method".into(), "start".into()),
            Matcher::UrlEncoded("version".into(), "2".into()),
            Matcher::UrlEncoded("path".into(), r#"["/home/#recycle/Photos/a.jpg"]"#.into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":true,"data":{"taskid":"FileStation_task_2"}}"#)
        .expect(1)
        .create_async()
        .await;

    let t = transport_for(&server);
    delete_recycle_item(&t, "SID", Some("TOK"), "/home/#recycle/Photos/a.jpg")
        .await
        .expect("delete ok");
    _del.assert_async().await;
}

#[tokio::test]
async fn delete_recycle_item_reports_failure_when_the_file_is_still_there() {
    let mut server = mockito::Server::new_async().await;
    let _src = mock_folder_files(&mut server, "/home/#recycle/Photos", &["a.jpg"]).await;
    let _del = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("SYNO.FileStation.Delete".into()))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = delete_recycle_item_with_polling(
        &t,
        "SID",
        None,
        "/home/#recycle/Photos/a.jpg",
        fast_polling(),
    )
    .await
    .unwrap_err();
    assert!(
        err.to_string().contains("still in the recycle bin"),
        "got {err:?}"
    );
}

#[tokio::test]
async fn delete_recycle_item_refuses_paths_outside_the_recycle_bin_without_any_network_call() {
    let mut server = mockito::Server::new_async().await;
    // A File Station Delete reaching the NAS for any of these is a live
    // original being destroyed.
    let _trap = server
        .mock("POST", "/webapi/entry.cgi")
        .expect(0)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    for bad in [
        "/home/Photos/Trip/2020/05/IMG_0001.JPG",
        "/home/#recycle/Photos/../../Photos/IMG_0001.JPG",
        "/home/#recycle/Photos",
        "/home/#recycle/Photos/",
        "/home/#recycle/other/a.jpg",
        "/volume1/homes/me/Photos/a.jpg",
    ] {
        let err = delete_recycle_item(&t, "SID", None, bad).await.unwrap_err();
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "{bad}: got {err:?}"
        );
    }
    _trap.assert_async().await;
}

#[tokio::test]
async fn restore_recycle_item_refuses_a_traversal_out_of_the_recycle_bin() {
    let mut server = mockito::Server::new_async().await;
    let _trap = server
        .mock("POST", "/webapi/entry.cgi")
        .expect(0)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = restore_recycle_item(&t, "SID", None, "/home/#recycle/Photos/../../Photos/a.jpg")
        .await
        .unwrap_err();
    assert!(
        matches!(err, CoreError::UnexpectedResponse { .. }),
        "got {err:?}"
    );
    _trap.assert_async().await;
}

#[tokio::test]
async fn delete_recycle_item_fails_closed_on_a_server_error() {
    let mut server = mockito::Server::new_async().await;
    let _pre = listed_once_before_delete(&mut server, "a.jpg").await;
    let _del = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("SYNO.FileStation.Delete".into()))
        .with_status(200)
        .with_body(r#"{"success":false,"error":{"code":401}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = delete_recycle_item(&t, "SID", None, "/home/#recycle/Photos/a.jpg")
        .await
        .unwrap_err();
    // REV-F2: File Station 401 is "unknown error", not a login failure.
    assert!(
        matches!(err, CoreError::UnexpectedResponse { .. }),
        "got {err:?}"
    );
}

// --- recycle_thumbnail --------------------------------------------------

#[tokio::test]
async fn recycle_thumbnail_returns_image_bytes() {
    let mut server = mockito::Server::new_async().await;
    let payload = b"THUMB-BYTES".to_vec();
    let _thumb = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.Thumb".into()),
            Matcher::UrlEncoded("method".into(), "get".into()),
            Matcher::UrlEncoded("path".into(), "/home/#recycle/Photos/a.jpg".into()),
            Matcher::UrlEncoded("size".into(), "small".into()),
        ]))
        .with_status(200)
        .with_header("content-type", "image/jpeg")
        .with_body(payload.clone())
        .create_async()
        .await;

    let t = transport_for(&server);
    let bytes = recycle_thumbnail(&t, "SID", None, "/home/#recycle/Photos/a.jpg", "small")
        .await
        .expect("thumb ok");
    assert_eq!(bytes, payload);
}

#[tokio::test]
async fn recycle_thumbnail_json_error_maps_to_core_error() {
    let mut server = mockito::Server::new_async().await;
    let _thumb = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::Any)
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":false,"error":{"code":401}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = recycle_thumbnail(&t, "SID", None, "/home/#recycle/Photos/a.jpg", "small")
        .await
        .unwrap_err();
    assert!(
        matches!(err, CoreError::UnexpectedResponse { .. }),
        "a JSON error must not be returned as image bytes, got {err:?}"
    );
}

// --- trigger_reindex ----------------------------------------------------

#[tokio::test]
async fn trigger_reindex_calls_foto_index() {
    let mut server = mockito::Server::new_async().await;
    let _reindex = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.Foto.Index".into()),
            Matcher::UrlEncoded("method".into(), "reindex".into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":true}"#)
        .expect(1)
        .create_async()
        .await;
    let t = transport_for(&server);
    trigger_reindex(&t, "SID", Some("TOK"))
        .await
        .expect("reindex ok");
    _reindex.assert_async().await;
}

#[tokio::test]
async fn trigger_reindex_fails_closed_on_a_server_error() {
    let mut server = mockito::Server::new_async().await;
    let _reindex = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("method=reindex".into()))
        .with_status(200)
        .with_body(r#"{"success":false,"error":{"code":400}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = trigger_reindex(&t, "SID", None).await.unwrap_err();
    assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
}

// --- recycle_bin_status -------------------------------------------------

/// Mock `SYNO.Core.User.Home get` (a GET, with the SynoToken header required,
/// like every other state read), returning `body`.
async fn mock_user_home(server: &mut mockito::ServerGuard, body: &str) -> mockito::Mock {
    server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", "TOK")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.Core.User.Home".into()),
            Matcher::UrlEncoded("version".into(), "1".into()),
            Matcher::UrlEncoded("method".into(), "get".into()),
            Matcher::UrlEncoded("_sid".into(), "SID".into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(body)
        .expect(1)
        .create_async()
        .await
}

#[tokio::test]
async fn recycle_bin_status_reads_enabled() {
    let mut server = mockito::Server::new_async().await;
    // The shape the real NAS returned on 2026-10-16.
    let m = mock_user_home(
        &mut server,
        r#"{"data":{"enable":true,"enable_domain":false,"enable_ldap":false,"enable_recycle_bin":true,"encryption":0,"location":"/volume1"},"success":true}"#,
    )
    .await;
    let t = transport_for(&server);
    assert_eq!(
        recycle_bin_status(&t, "SID", Some("TOK")).await.unwrap(),
        RecycleBinStatus::Enabled
    );
    m.assert_async().await;
}

#[tokio::test]
async fn recycle_bin_status_reads_disabled() {
    let mut server = mockito::Server::new_async().await;
    let _m = mock_user_home(
        &mut server,
        r#"{"data":{"enable":true,"enable_recycle_bin":false},"success":true}"#,
    )
    .await;
    let t = transport_for(&server);
    assert_eq!(
        recycle_bin_status(&t, "SID", Some("TOK")).await.unwrap(),
        RecycleBinStatus::Disabled
    );
}

#[tokio::test]
async fn recycle_bin_status_is_unknown_when_the_field_is_missing() {
    let mut server = mockito::Server::new_async().await;
    let _m = mock_user_home(&mut server, r#"{"data":{"enable":true},"success":true}"#).await;
    let t = transport_for(&server);
    assert_eq!(
        recycle_bin_status(&t, "SID", Some("TOK")).await.unwrap(),
        RecycleBinStatus::Unknown
    );
}

#[tokio::test]
async fn recycle_bin_status_is_unknown_on_a_permission_error() {
    // DSM error 105 is "permission denied", the expected answer for a
    // non-admin account.
    let mut server = mockito::Server::new_async().await;
    let _m = mock_user_home(&mut server, r#"{"success":false,"error":{"code":105}}"#).await;
    let t = transport_for(&server);
    assert_eq!(
        recycle_bin_status(&t, "SID", Some("TOK")).await.unwrap(),
        RecycleBinStatus::Unknown
    );
}

#[tokio::test]
async fn recycle_bin_status_propagates_an_auth_error() {
    let mut server = mockito::Server::new_async().await;
    let _m = mock_user_home(&mut server, r#"{"success":false,"error":{"code":400}}"#).await;
    let t = transport_for(&server);
    let err = recycle_bin_status(&t, "SID", Some("TOK"))
        .await
        .unwrap_err();
    assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
}

#[tokio::test]
async fn recycle_bin_status_propagates_an_otp_error() {
    let mut server = mockito::Server::new_async().await;
    let _m = mock_user_home(&mut server, r#"{"success":false,"error":{"code":403}}"#).await;
    let t = transport_for(&server);
    let err = recycle_bin_status(&t, "SID", Some("TOK"))
        .await
        .unwrap_err();
    assert!(matches!(err, CoreError::OtpRequired), "got {err:?}");
}

// --- R1-6: File Station paging must be bounded ---------------------------

/// A full File Station page (1000 entries) whose paths start at `start`.
fn full_page_body(folder: &str, start: usize) -> String {
    let files: Vec<String> = (start..start + 1000)
        .map(|i| {
            format!(
                r#"{{"isdir":false,"name":"F{i}.JPG","path":"{folder}/F{i}.JPG","additional":{{"size":1,"time":{{"mtime":{i}}}}}}}"#
            )
        })
        .collect();
    format!(
        r#"{{"success":true,"data":{{"files":[{}]}}}}"#,
        files.join(",")
    )
}

/// DSM (or a caching proxy) ignoring `offset` returns the same full page
/// forever. The recycle listing must stop with an error, not loop.
#[tokio::test]
async fn list_recycle_photos_stops_when_paging_makes_no_progress() {
    let mut server = mockito::Server::new_async().await;
    let root = "/home/#recycle/Photos";
    let m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("folder_path".into(), root.into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(full_page_body(root, 0))
        .expect_at_most(3)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        list_recycle_photos(&t, "SID", None, 0, 50),
    )
    .await
    .expect("the listing must not hang");
    assert!(result.is_err(), "a non-advancing listing must fail");
    m.assert_async().await;
}

/// The restore precheck lists the destination folder. If that listing never
/// advances, the restore must fail before any move is queued.
#[tokio::test]
async fn restore_precheck_stops_when_paging_makes_no_progress() {
    let mut server = mockito::Server::new_async().await;
    let dest = "/home/Photos";
    let list = server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("folder_path".into(), dest.into()),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(full_page_body(dest, 0))
        .expect_at_most(3)
        .create_async()
        .await;
    let mv = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Any)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .expect(0)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        restore_recycle_item_with_polling(
            &t,
            "SID",
            None,
            "/home/#recycle/Photos/a.jpg",
            TaskPolling {
                attempts: 1,
                interval: std::time::Duration::from_millis(1),
            },
        ),
    )
    .await
    .expect("the restore precheck must not hang");
    assert!(result.is_err(), "a non-advancing precheck must fail");
    list.assert_async().await;
    mv.assert_async().await;
}

/// Even when every page is new, a folder listing stops at a hard page cap,
/// so a server that never returns a short page cannot grow memory forever.
/// The restore precheck fails closed at the cap and queues no move.
#[tokio::test]
async fn restore_precheck_stops_at_the_page_cap() {
    let mut server = mockito::Server::new_async().await;
    let dest = "/home/Photos";
    let mut pages = Vec::new();
    for page in 0..40usize {
        pages.push(
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(Matcher::AllOf(vec![
                    Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                    Matcher::UrlEncoded("folder_path".into(), dest.into()),
                    Matcher::UrlEncoded("offset".into(), (page * 1000).to_string()),
                ]))
                .with_status(200)
                .with_header("content-type", "application/json")
                .with_body(full_page_body(dest, page * 1000))
                .create_async()
                .await,
        );
    }
    let mv = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Any)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .expect(0)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(30),
        restore_recycle_item_with_polling(
            &t,
            "SID",
            None,
            "/home/#recycle/Photos/a.jpg",
            TaskPolling {
                attempts: 1,
                interval: std::time::Duration::from_millis(1),
            },
        ),
    )
    .await
    .expect("the restore precheck must not hang");
    assert!(
        result.is_err(),
        "the precheck must fail closed at the page cap"
    );
    assert!(
        !pages[39].matched_async().await,
        "paging must stop before the 40th page"
    );
    mv.assert_async().await;
}

// --- R1-5: the newest deletions survive the 5000 file cap -----------------

/// Folder B holds 5000 old files and is walked first; folder A holds the file
/// deleted a moment ago. "Recently Deleted" must still show it first.
#[tokio::test]
async fn list_recycle_photos_keeps_the_newest_deletion_past_the_file_cap() {
    let mut server = mockito::Server::new_async().await;
    let root = "/home/#recycle/Photos";
    let a = "/home/#recycle/Photos/A";
    let b = "/home/#recycle/Photos/B";
    let _root = mock_list_folder(
        &mut server,
        root,
        &format!(
            r#"{{"success":true,"data":{{"files":[
                {{"isdir":true,"name":"A","path":"{a}"}},
                {{"isdir":true,"name":"B","path":"{b}"}}
            ]}}}}"#
        ),
    );
    let mut b_pages = Vec::new();
    for page in 0..6usize {
        let body = if page < 5 {
            full_page_body(b, page * 1000)
        } else {
            r#"{"success":true,"data":{"files":[]}}"#.to_string()
        };
        b_pages.push(
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(Matcher::AllOf(vec![
                    Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                    Matcher::UrlEncoded("folder_path".into(), b.into()),
                    Matcher::UrlEncoded("offset".into(), (page * 1000).to_string()),
                ]))
                .with_status(200)
                .with_header("content-type", "application/json")
                .with_body(body)
                .create_async()
                .await,
        );
    }
    let _a = mock_list_folder(
        &mut server,
        a,
        &format!(
            r#"{{"success":true,"data":{{"files":[
                {{"isdir":false,"name":"NEW.JPG","path":"{a}/NEW.JPG","additional":{{"size":1,"time":{{"mtime":999999}}}}}}
            ]}}}}"#
        ),
    );
    let t = transport_for(&server);
    let items = list_recycle_photos(&t, "SID", None, 0, 50)
        .await
        .expect("listing ok");
    assert_eq!(items.len(), 50);
    assert_eq!(
        items[0].filename, "NEW.JPG",
        "the newest deletion must be first, got {:?}",
        items[0]
    );
    assert!(items[1].deleted_at >= items[2].deleted_at);
}

// --- walk_recycle_photos: is it the whole bin? --------------------------

/// Mocks one folder per entry of `folders` and walks the bin.
async fn walk(folders: &[(&str, &str)]) -> models::RecycleBinContents {
    let mut server = mockito::Server::new_async().await;
    let _mocks: Vec<_> = folders
        .iter()
        .map(|(path, body)| mock_list_folder(&mut server, path, body))
        .collect();
    walk_recycle_photos(&transport_for(&server), "SID", None)
        .await
        .expect("walk ok")
}

fn fs_list(entries: &str) -> String {
    format!(r#"{{"success":true,"data":{{"files":[{entries}]}}}}"#)
}

fn fs_file(folder: &str, name: &str) -> String {
    format!(
        r#"{{"isdir":false,"name":"{name}","path":"{folder}/{name}","additional":{{"size":1,"time":{{"mtime":1}}}}}}"#
    )
}

#[tokio::test]
async fn a_bin_that_could_be_read_to_the_end_is_complete() {
    let root = "/home/#recycle/Photos";
    let sub = "/home/#recycle/Photos/sub";
    let bin = walk(&[
        (root, ROOT_WITH_SUBFOLDER),
        (sub, &fs_list(&fs_file(sub, "a.jpg"))),
    ])
    .await;
    assert!(bin.complete);
    assert_eq!(bin.items.len(), 1);

    let bin = walk(&[(root, r#"{"success":false,"error":{"code":408}}"#)]).await;
    assert!(
        bin.complete,
        "a bin that was never used is known to be empty"
    );
    assert!(bin.items.is_empty());
}

#[tokio::test]
async fn a_bin_with_a_skipped_folder_is_not_complete() {
    for code in [407, 408] {
        let bin = walk(&[
            ("/home/#recycle/Photos", ROOT_WITH_SUBFOLDER),
            (
                "/home/#recycle/Photos/sub",
                &format!(r#"{{"success":false,"error":{{"code":{code}}}}}"#),
            ),
        ])
        .await;
        assert!(!bin.complete, "code {code}");
    }
}

#[tokio::test]
async fn a_bin_with_an_entry_that_cannot_be_read_is_not_complete() {
    let root = "/home/#recycle/Photos";
    for (odd, items) in [
        (r#"{"isdir":false,"name":"b.jpg"}"#, 1),
        // Could be a folder with files in it.
        (r#"{"name":"b","path":"/b","additional":{"size":1}}"#, 2),
        // Cannot be found by its size.
        (r#"{"isdir":false,"name":"b.jpg","path":"/b.jpg"}"#, 2),
    ] {
        let entries = format!("{},{odd}", fs_file(root, "a.jpg"));
        let bin = walk(&[(root, &fs_list(&entries))]).await;
        assert!(!bin.complete, "{odd}");
        assert_eq!(bin.items.len(), items, "the others are still listed: {odd}");
    }
    let bin = walk(&[(root, r#"{"success":true,"data":{}}"#)]).await;
    assert!(!bin.complete, "no list at all");
}

/// An entry that goes away between two pages moves another one to a place that
/// was read already. Also a NAS that gives fewer than asked for.
#[tokio::test]
async fn a_bin_that_lists_fewer_entries_than_it_counts_is_not_complete() {
    let root = "/home/#recycle/Photos";
    // (entries on both pages, what both pages count)
    for (entries, totals, complete) in [
        ([1000, 500], [1500, 1500], true),
        ([1000, 499], [1500, 1499], false),
        ([700, 0], [1500, 1500], false),
    ] {
        let mut server = mockito::Server::new_async().await;
        let mut mocks = Vec::new();
        for page in 0..2usize {
            let names: Vec<_> = (0..entries[page])
                .map(|i| fs_file(root, &format!("{page}-{i}.jpg")))
                .collect();
            mocks.push(
                server
                    .mock("GET", "/webapi/entry.cgi")
                    .match_query(Matcher::UrlEncoded(
                        "offset".into(),
                        (page * 1000).to_string(),
                    ))
                    .with_body(format!(
                        r#"{{"success":true,"data":{{"total":{},"files":[{}]}}}}"#,
                        totals[page],
                        names.join(",")
                    ))
                    .create_async()
                    .await,
            );
        }
        let bin = walk_recycle_photos(&transport_for(&server), "SID", None)
            .await
            .expect("walk ok");
        assert_eq!(bin.complete, complete, "{entries:?} of {totals:?}");
    }
}

/// Six folders deep is read, the seventh is not.
#[tokio::test]
async fn a_bin_with_a_folder_that_is_too_deep_is_not_complete() {
    for (levels, complete) in [(6, true), (7, false)] {
        let mut path = "/home/#recycle/Photos".to_string();
        let mut folders = Vec::new();
        for level in 1..=levels {
            let next = format!("{path}/{level}");
            let entry = format!(r#"{{"isdir":true,"name":"{level}","path":"{next}"}}"#);
            folders.push((path, fs_list(&entry)));
            path = next;
        }
        let file = fs_list(&fs_file(&path, "deep.jpg"));
        folders.push((path, file));
        let folders: Vec<_> = folders
            .iter()
            .map(|(path, body)| (path.as_str(), body.as_str()))
            .collect();
        let bin = walk(&folders).await;
        assert_eq!(bin.complete, complete, "{levels} levels");
        assert_eq!(bin.items.len(), usize::from(complete), "{levels} levels");
    }
}

/// Exactly as many files as are kept is still the whole bin, one more is not.
/// With 10 000 the last ones are dropped during the walk and not at its end.
#[tokio::test]
async fn a_bin_with_more_files_than_are_kept_is_not_complete() {
    let root = "/home/#recycle/Photos";
    for (files, complete) in [(5000usize, true), (5001, false), (10_000, false)] {
        let mut server = mockito::Server::new_async().await;
        let mut mocks = Vec::new();
        for page in 0..=files / 1000 {
            let names: Vec<_> = (page * 1000..files.min((page + 1) * 1000))
                .map(|i| fs_file(root, &format!("{i}.jpg")))
                .collect();
            mocks.push(
                server
                    .mock("GET", "/webapi/entry.cgi")
                    .match_query(Matcher::UrlEncoded(
                        "offset".into(),
                        (page * 1000).to_string(),
                    ))
                    .with_body(fs_list(&names.join(",")))
                    .create_async()
                    .await,
            );
        }
        let bin = walk_recycle_photos(&transport_for(&server), "SID", None)
            .await
            .expect("walk ok");
        assert_eq!(bin.complete, complete, "{files} files");
        assert_eq!(bin.items.len(), 5000, "{files} files");
    }
}

// --- R1-11: a timeout names the real cause --------------------------------

/// Mock the recycle folder listing to fail on every poll with `body`.
async fn failing_recycle_listing(server: &mut mockito::ServerGuard, status: usize, body: &str) {
    server
        .mock("GET", "/webapi/entry.cgi")
        .match_query(Matcher::AllOf(vec![
            Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
            Matcher::UrlEncoded("folder_path".into(), "/home/#recycle/Photos".into()),
        ]))
        .with_status(status)
        .with_header("content-type", "application/json")
        .with_body(body)
        .create_async()
        .await;
}

#[tokio::test]
async fn restore_timeout_after_failed_polls_names_the_poll_error() {
    let mut server = mockito::Server::new_async().await;
    let _dest = mock_folder_files(&mut server, "/home/Photos", &[]).await;
    failing_recycle_listing(&mut server, 200, "not json at all").await;
    let _mv = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("SYNO.FileStation.CopyMove".into()))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = restore_recycle_item_with_polling(
        &t,
        "SID",
        None,
        "/home/#recycle/Photos/a.jpg",
        fast_polling(),
    )
    .await
    .unwrap_err();
    let msg = err.to_string();
    assert!(
        !msg.contains("still in the recycle bin"),
        "no poll ever saw the file, so do not claim it is still there: {msg}"
    );
    assert!(msg.contains("could not confirm"), "{msg}");
    assert!(
        msg.contains("parse"),
        "the poll error should be named: {msg}"
    );
}

#[tokio::test]
async fn delete_timeout_after_failed_polls_names_the_poll_error() {
    let mut server = mockito::Server::new_async().await;
    let _pre = listed_once_before_delete(&mut server, "a.jpg").await;
    failing_recycle_listing(&mut server, 503, "Service Unavailable").await;
    let _del = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Regex("SYNO.FileStation.Delete".into()))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .create_async()
        .await;
    let t = transport_for(&server);
    let err = delete_recycle_item_with_polling(
        &t,
        "SID",
        None,
        "/home/#recycle/Photos/a.jpg",
        fast_polling(),
    )
    .await
    .unwrap_err();
    let msg = err.to_string();
    assert!(!msg.contains("still in the recycle bin"), "{msg}");
    assert!(msg.contains("could not confirm"), "{msg}");
}

// --- VF-2: the in-loop trim keeps the newest ------------------------------

/// One folder of 11 000 files, oldest first, so the newest are walked LAST.
/// That is more than twice the 5000 file cap, so the walk trims in the loop
/// (at 10 000) before it has seen the newest 1000. The listing must still be
/// exactly the newest 5000, newest first.
#[tokio::test]
async fn list_recycle_photos_in_loop_trim_keeps_the_newest_of_a_huge_folder() {
    let mut server = mockito::Server::new_async().await;
    let root = "/home/#recycle/Photos";
    let mut pages = Vec::new();
    for page in 0..12usize {
        let body = if page < 11 {
            full_page_body(root, page * 1000)
        } else {
            r#"{"success":true,"data":{"files":[]}}"#.to_string()
        };
        pages.push(
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(Matcher::AllOf(vec![
                    Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                    Matcher::UrlEncoded("folder_path".into(), root.into()),
                    Matcher::UrlEncoded("offset".into(), (page * 1000).to_string()),
                ]))
                .with_status(200)
                .with_header("content-type", "application/json")
                .with_body(body)
                .expect(1)
                .create_async()
                .await,
        );
    }
    let t = transport_for(&server);
    let started = std::time::Instant::now();
    let items = list_recycle_photos(&t, "SID", None, 0, 10_000)
        .await
        .expect("listing ok");
    eprintln!(
        "VF-2 walk of 11000 files in 12 pages took {:?}",
        started.elapsed()
    );
    assert_eq!(items.len(), 5000, "the cap keeps exactly 5000");
    assert_eq!(items[0].filename, "F10999.JPG", "newest first");
    assert_eq!(
        items[4999].filename, "F6000.JPG",
        "the 5000 kept must be the newest 5000 (F6000 to F10999)"
    );
    assert!(items.windows(2).all(|w| w[0].deleted_at > w[1].deleted_at));
    for p in &pages {
        p.assert_async().await;
    }
}
