//! R1-4: DSM answers 106 (session timeout), 107 (session interrupted by a
//! duplicate login) and 119 (SID not found) when the session is gone. They
//! must map to `Auth`, the variant callers already treat as "sign in again",
//! not to a generic `UnexpectedResponse`. All traffic goes to a localhost
//! mock server.

mod common;

use common::{bin_page, delete_of, name_page, restore_of, user_home, TOKEN};
use mockito::Matcher;
use models::{CoreError, RecycleBinStatus};
use synology_api::recycle::{recycle_bin_status, restore_recycle_item_with_polling, TaskPolling};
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

#[test]
fn session_codes_map_to_auth() {
    for code in [106, 107, 119] {
        let err = synology_api::map_error_code(code);
        assert!(
            matches!(err, CoreError::Auth { .. }),
            "code {code} should be Auth, got {err:?}"
        );
    }
}

#[tokio::test]
async fn recycle_bin_status_surfaces_an_expired_session() {
    for code in [106, 107, 119] {
        let mut server = mockito::Server::new_async().await;
        let _m = server
            .mock("GET", "/webapi/entry.cgi")
            .match_header("X-SYNO-TOKEN", TOKEN)
            .match_query(user_home())
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(format!(r#"{{"success":false,"error":{{"code":{code}}}}}"#))
            .create_async()
            .await;
        let t = transport_for(&server);
        let result = recycle_bin_status(&t, "SID", Some(TOKEN)).await;
        assert!(
            matches!(result, Err(CoreError::Auth { .. })),
            "code {code}: an expired session is not an unknown bin state, got {result:?}"
        );
        assert_ne!(result.ok(), Some(RecycleBinStatus::Unknown));
    }
}

/// The restore precheck lists the destination folder. When that listing
/// says the session is gone, the restore stops with `Auth` and queues no
/// move.
#[tokio::test]
async fn restore_with_an_expired_session_is_auth_and_moves_nothing() {
    let mut server = mockito::Server::new_async().await;
    let _list = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(name_page("/home/Photos", 0))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(r#"{"success":false,"error":{"code":119}}"#)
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
    let result = restore_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        TaskPolling {
            attempts: 2,
            interval: std::time::Duration::from_millis(1),
        },
    )
    .await;
    assert!(
        matches!(result, Err(CoreError::Auth { .. })),
        "got {result:?}"
    );
    mv.assert_async().await;
}

/// Mock one `SYNO.FileStation.List` of `folder` answering `body`, `hits`
/// times at most (`None` for no limit).
async fn list_mock(
    server: &mut mockito::ServerGuard,
    query: Matcher,
    body: &str,
    hits: Option<usize>,
) -> mockito::Mock {
    let mut m = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(query)
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(body);
    if let Some(n) = hits {
        m = m.expect(n);
    }
    m.create_async().await
}

fn fast() -> TaskPolling {
    TaskPolling {
        attempts: 3,
        interval: std::time::Duration::from_millis(1),
    }
}

/// VF-5: the move was queued, then the session expired while polling for
/// completion. The error stays `Auth` (sign in again) but must still say the
/// restore may or may not have finished, since the task was already sent.
#[tokio::test]
async fn restore_poll_hit_by_an_expired_session_keeps_the_uncertain_wording() {
    let mut server = mockito::Server::new_async().await;
    let _dest = list_mock(
        &mut server,
        name_page("/home/Photos", 0),
        r#"{"success":true,"data":{"files":[]}}"#,
        None,
    )
    .await;
    let _poll = list_mock(
        &mut server,
        name_page("/home/#recycle/Photos", 0),
        r#"{"success":false,"error":{"code":119}}"#,
        None,
    )
    .await;
    let mv = server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_body(restore_of("a.jpg", "/home/#recycle/Photos", "/home/Photos"))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .expect(1)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = restore_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        fast(),
    )
    .await;
    match result {
        Err(CoreError::Auth { message }) => {
            assert!(
                message.contains("may or may not have finished"),
                "{message}"
            );
            assert!(message.contains("a.jpg"), "{message}");
            assert!(
                message.contains("119"),
                "the cause should be named: {message}"
            );
        }
        other => panic!("expected Auth with the uncertain wording, got {other:?}"),
    }
    mv.assert_async().await;
}

/// VF-5, delete side: the precheck saw the file, the delete was queued, then
/// every completion poll answered 119.
#[tokio::test]
async fn delete_poll_hit_by_an_expired_session_keeps_the_uncertain_wording() {
    let mut server = mockito::Server::new_async().await;
    let folder = "/home/#recycle/Photos";
    let _pre = list_mock(
        &mut server,
        bin_page(folder, 0),
        &format!(
            r#"{{"success":true,"data":{{"files":[{{"isdir":false,"name":"a.jpg","path":"{folder}/a.jpg"}}]}}}}"#
        ),
        Some(1),
    )
    .await;
    let _poll = list_mock(
        &mut server,
        name_page(folder, 0),
        r#"{"success":false,"error":{"code":119}}"#,
        None,
    )
    .await;
    let del = server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_body(delete_of("/home/#recycle/Photos/a.jpg"))
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .expect(1)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = synology_api::recycle::delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        fast(),
    )
    .await;
    match result {
        Err(CoreError::Auth { message }) => {
            assert!(
                message.contains("may or may not have finished"),
                "{message}"
            );
            assert!(message.contains("permanent delete"), "{message}");
        }
        other => panic!("expected Auth with the uncertain wording, got {other:?}"),
    }
    del.assert_async().await;
}
