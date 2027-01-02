//! REV-F2: File Station numbers its own errors from 400 up (400 invalid
//! parameter, 401 unknown error, 403 invalid user for this file operation,
//! 408 no such file, and so on). Those are file errors, not the login codes
//! that `SYNO.API.Auth` uses for the same numbers, so a File Station call must
//! never turn them into `Auth` ("sign in again") or `OtpRequired` ("enter a
//! one-time code"). Only the common session codes 106, 107 and 119 stay
//! `Auth`. All traffic goes to a localhost mock server.

mod common;

use common::{bin_page, bin_thumbnail, delete_of, exactly, name_page, restore_of, TOKEN};
use mockito::Matcher;
use models::CoreError;
use synology_api::recycle::{
    delete_recycle_item_with_polling, recycle_thumbnail, restore_recycle_item,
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
        attempts: 3,
        interval: std::time::Duration::from_millis(1),
    }
}

/// The restore that every test here asks for.
fn restore_a_jpg() -> Matcher {
    restore_of("a.jpg", "/home/#recycle/Photos", "/home/Photos")
}

fn fs_error(code: i64) -> String {
    format!(r#"{{"success":false,"error":{{"code":{code}}}}}"#)
}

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

fn assert_file_error(result: &Result<impl std::fmt::Debug, CoreError>, code: i64) {
    match result {
        Err(CoreError::UnexpectedResponse { message }) => {
            assert!(
                message.contains(&code.to_string()),
                "code {code} should be named: {message}"
            )
        }
        other => panic!("code {code}: a File Station error is not a login problem, got {other:?}"),
    }
}

/// The move is refused with a File Station error: the user must not be sent
/// to the sign in screen or asked for a one-time code.
#[tokio::test]
async fn a_refused_restore_move_is_a_file_error() {
    for code in [400, 401, 403, 404] {
        let mut server = mockito::Server::new_async().await;
        let _dest = list_mock(
            &mut server,
            name_page("/home/Photos", 0),
            r#"{"success":true,"data":{"files":[]}}"#,
            None,
        )
        .await;
        let _mv = server
            .mock("POST", "/webapi/entry.cgi")
            .match_header("X-SYNO-TOKEN", TOKEN)
            .match_body(restore_a_jpg())
            .with_status(200)
            .with_body(fs_error(code))
            .create_async()
            .await;
        let t = transport_for(&server);
        let result =
            restore_recycle_item(&t, "SID", Some(TOKEN), "/home/#recycle/Photos/a.jpg").await;
        assert_file_error(&result, code);
    }
}

/// The move was queued, then a completion poll got a File Station error.
/// The outcome is unknown, so the error must keep the "may or may not have
/// finished" wording and must not read as an ended session or an OTP prompt.
#[tokio::test]
async fn a_restore_poll_file_error_keeps_the_uncertain_wording() {
    for code in [400, 403, 404] {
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
            &fs_error(code),
            None,
        )
        .await;
        let mv = server
            .mock("POST", "/webapi/entry.cgi")
            .match_header("X-SYNO-TOKEN", TOKEN)
            .match_body(restore_a_jpg())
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
            Err(CoreError::UnexpectedResponse { message }) => {
                assert!(
                    message.contains("may or may not have finished"),
                    "code {code}: {message}"
                );
                assert!(!message.contains("session ended"), "code {code}: {message}");
            }
            other => panic!("code {code}: expected an uncertain file error, got {other:?}"),
        }
        mv.assert_async().await;
    }
}

/// Delete side of the same poll.
#[tokio::test]
async fn a_delete_poll_file_error_keeps_the_uncertain_wording() {
    for code in [400, 401, 403] {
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
        let _poll = list_mock(&mut server, name_page(folder, 0), &fs_error(code), None).await;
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
        let result = delete_recycle_item_with_polling(
            &t,
            "SID",
            Some(TOKEN),
            "/home/#recycle/Photos/a.jpg",
            fast(),
        )
        .await;
        match result {
            Err(CoreError::UnexpectedResponse { message }) => {
                assert!(
                    message.contains("may or may not have finished"),
                    "code {code}: {message}"
                );
            }
            other => panic!("code {code}: expected an uncertain file error, got {other:?}"),
        }
        del.assert_async().await;
    }
}

/// The delete precheck listing fails with a File Station error: refused, no
/// delete sent, and not a login problem.
#[tokio::test]
async fn a_delete_precheck_file_error_refuses_without_a_login_prompt() {
    let mut server = mockito::Server::new_async().await;
    let pre = list_mock(
        &mut server,
        bin_page("/home/#recycle/Photos", 0),
        &fs_error(403),
        None,
    )
    .await;
    let del = server
        .mock("POST", "/webapi/entry.cgi")
        .match_body(Matcher::Any)
        .with_status(200)
        .with_body(r#"{"success":true}"#)
        .expect(0)
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        fast(),
    )
    .await;
    assert_file_error(&result, 403);
    pre.assert_async().await;
    del.assert_async().await;
}

/// A recycle bin listing that fails with a File Station error is an error
/// (never an empty bin) and not a login problem.
#[tokio::test]
async fn a_recycle_listing_file_error_is_a_file_error() {
    for code in [400, 404] {
        let mut server = mockito::Server::new_async().await;
        let _root = list_mock(
            &mut server,
            bin_page("/home/#recycle/Photos", 0),
            &fs_error(code),
            None,
        )
        .await;
        let t = transport_for(&server);
        let result =
            synology_api::recycle::list_recycle_photos(&t, "SID", Some(TOKEN), 0, 50).await;
        assert_file_error(&result, code);
    }
}

/// A recycle thumbnail answered with a JSON File Station error.
#[tokio::test]
async fn a_recycle_thumbnail_file_error_is_a_file_error() {
    let mut server = mockito::Server::new_async().await;
    let _thumb = server
        .mock("GET", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(bin_thumbnail("/home/#recycle/Photos/a.jpg"))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(fs_error(404))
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
    assert_file_error(&result, 404);
}

/// A multipart form of exactly these fields, and then the file `a.jpg`.
fn upload_form(fields: &[(&str, &str)]) -> Matcher {
    let parts: String = fields
        .iter()
        .map(|(name, value)| format!("--[^\r\n]+\r\n[^\r\n]*name=\"{name}\"\r\n\r\n{value}\r\n"))
        .collect();
    Matcher::Regex(format!(
        "^{parts}--[^\r\n]+\r\n[^\r\n]*name=\"file\"; filename=\"a.jpg\"\r\n"
    ))
}

/// An upload refused by File Station (for example a name clash or a bad
/// folder) is a file error.
#[tokio::test]
async fn a_refused_upload_is_a_file_error() {
    let mut server = mockito::Server::new_async().await;
    let _up = server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_query(exactly(&[("_sid", "SID"), ("SynoToken", TOKEN)]))
        .match_body(upload_form(&[
            ("api", "SYNO.FileStation.Upload"),
            ("version", "2"),
            ("method", "upload"),
            ("path", "/home/Photos/Edited"),
            ("create_parents", "true"),
            ("overwrite", "false"),
        ]))
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(fs_error(401))
        .create_async()
        .await;
    let t = transport_for(&server);
    let result = synology_api::upload::upload_file(
        &t,
        "SID",
        Some(TOKEN),
        "/home/Photos/Edited",
        "a.jpg",
        b"x",
    )
    .await;
    assert_file_error(&result, 401);
}

/// The common session codes still mean "sign in again" on File Station calls.
#[tokio::test]
async fn session_codes_on_a_file_station_call_stay_auth() {
    for code in [106, 107, 119] {
        let mut server = mockito::Server::new_async().await;
        let _dest = list_mock(
            &mut server,
            name_page("/home/Photos", 0),
            r#"{"success":true,"data":{"files":[]}}"#,
            None,
        )
        .await;
        let _mv = server
            .mock("POST", "/webapi/entry.cgi")
            .match_header("X-SYNO-TOKEN", TOKEN)
            .match_body(restore_a_jpg())
            .with_status(200)
            .with_body(fs_error(code))
            .create_async()
            .await;
        let t = transport_for(&server);
        let result =
            restore_recycle_item(&t, "SID", Some(TOKEN), "/home/#recycle/Photos/a.jpg").await;
        assert!(
            matches!(result, Err(CoreError::Auth { .. })),
            "code {code}: got {result:?}"
        );
    }
}

/// Long enough that a test only ends early if the poll itself gives up.
fn long() -> TaskPolling {
    TaskPolling {
        attempts: 40,
        interval: std::time::Duration::from_millis(1),
    }
}

fn assert_uncertain(result: Result<(), CoreError>, code: i64) {
    match result {
        Err(CoreError::UnexpectedResponse { message }) => {
            assert!(
                message.contains("may or may not have finished"),
                "{message}"
            );
            assert!(message.contains(&code.to_string()), "{message}");
        }
        other => panic!("code {code}: expected an uncertain file error, got {other:?}"),
    }
}

/// REV-F2a: once a restore is queued, five completion polls in a row that
/// answer with the same File Station code end the wait. The outcome is still
/// reported as unknown.
#[tokio::test]
async fn a_restore_poll_gives_up_after_the_same_file_error_five_times() {
    let mut server = mockito::Server::new_async().await;
    let empty = r#"{"success":true,"data":{"files":[]}}"#;
    let _dest = list_mock(&mut server, name_page("/home/Photos", 0), empty, None).await;
    let poll = list_mock(
        &mut server,
        name_page("/home/#recycle/Photos", 0),
        &fs_error(403),
        Some(5),
    )
    .await;
    let mv = queue_mock(&mut server, restore_a_jpg()).await;
    let t = transport_for(&server);
    let result = restore_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        long(),
    )
    .await;
    assert_uncertain(result, 403);
    poll.assert_async().await;
    mv.assert_async().await;
}

/// REV-F2a, delete side.
#[tokio::test]
async fn a_delete_poll_gives_up_after_the_same_file_error_five_times() {
    let mut server = mockito::Server::new_async().await;
    let folder = "/home/#recycle/Photos";
    let _pre = list_mock(&mut server, bin_page(folder, 0), A_JPG_LISTED, Some(1)).await;
    let poll = list_mock(&mut server, name_page(folder, 0), &fs_error(400), Some(5)).await;
    let del = queue_mock(&mut server, delete_of("/home/#recycle/Photos/a.jpg")).await;
    let t = transport_for(&server);
    let result = delete_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        long(),
    )
    .await;
    assert_uncertain(result, 400);
    poll.assert_async().await;
    del.assert_async().await;
}

/// REV-F2a: only the same code in a row counts. Runs of four that are broken
/// by another code, by a listing that still shows the file or by an unreadable
/// answer are all retried, and the restore is confirmed in the end.
#[tokio::test]
async fn a_restore_poll_keeps_retrying_when_the_file_errors_are_not_in_a_row() {
    let mut server = mockito::Server::new_async().await;
    let folder = "/home/#recycle/Photos";
    let empty = r#"{"success":true,"data":{"files":[]}}"#;
    let _dest = list_mock(&mut server, name_page("/home/Photos", 0), empty, None).await;
    let mut polls = Vec::new();
    // Served in this order: a mock answers until its expected hits are used.
    for (body, hits) in [
        (fs_error(403), 4),
        (fs_error(400), 4),
        (A_JPG_LISTED.to_string(), 1),
        (fs_error(400), 4),
        ("<html>busy</html>".to_string(), 1),
        (fs_error(400), 4),
        (empty.to_string(), 1),
    ] {
        polls.push(list_mock(&mut server, name_page(folder, 0), &body, Some(hits)).await);
    }
    let mv = queue_mock(&mut server, restore_a_jpg()).await;
    let t = transport_for(&server);
    restore_recycle_item_with_polling(
        &t,
        "SID",
        Some(TOKEN),
        "/home/#recycle/Photos/a.jpg",
        long(),
    )
    .await
    .expect("errors that do not repeat in a row are retried");
    for poll in polls {
        poll.assert_async().await;
    }
    mv.assert_async().await;
}

const A_JPG_LISTED: &str = r##"{"success":true,"data":{"files":[{"isdir":false,"name":"a.jpg","path":"/home/#recycle/Photos/a.jpg"}]}}"##;

/// A File Station write that is accepted once and answers with a task id.
async fn queue_mock(server: &mut mockito::ServerGuard, form: Matcher) -> mockito::Mock {
    server
        .mock("POST", "/webapi/entry.cgi")
        .match_header("X-SYNO-TOKEN", TOKEN)
        .match_body(form)
        .with_status(200)
        .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
        .expect(1)
        .create_async()
        .await
}
