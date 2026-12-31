use mockito::Matcher;
use models::{CoreError, Space};
use synology_api::set_favorite;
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

#[tokio::test]
async fn set_favorite_sends_the_ids_the_flag_and_the_token() {
    for (favorite, text) in [(true, "true"), (false, "false")] {
        let mut server = mockito::Server::new_async().await;
        let call = server
            .mock("POST", "/webapi/entry.cgi")
            .match_header("X-SYNO-TOKEN", "TOK")
            .match_body(Matcher::AllOf(vec![
                Matcher::UrlEncoded("api".into(), "SYNO.Foto.Browse.Item".into()),
                Matcher::UrlEncoded("method".into(), "set_favorite".into()),
                Matcher::UrlEncoded("version".into(), "7".into()),
                Matcher::UrlEncoded("id".into(), "[5,6]".into()),
                Matcher::UrlEncoded("favorite".into(), text.into()),
                Matcher::UrlEncoded("_sid".into(), "SID".into()),
            ]))
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;
        set_favorite(
            &transport_for(&server),
            "SID",
            Space::Personal,
            &[5, 6],
            favorite,
            7,
            Some("TOK"),
        )
        .await
        .expect("set_favorite ok");
        call.assert_async().await;
    }
}

#[tokio::test]
async fn set_favorite_reports_a_refusal() {
    let mut server = mockito::Server::new_async().await;
    let _call = server
        .mock("POST", "/webapi/entry.cgi")
        .with_body(r#"{"success":false,"error":{"code":119}}"#)
        .create_async()
        .await;
    let result = set_favorite(
        &transport_for(&server),
        "SID",
        Space::Personal,
        &[5],
        true,
        7,
        None,
    )
    .await;
    assert!(
        matches!(result, Err(CoreError::Auth { .. })),
        "got {result:?}"
    );
}
