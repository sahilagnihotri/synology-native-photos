//! R1-1: the HTTP client must never follow a redirect. A 307 or 308 replays
//! the POST body (password, OTP, `_sid`) and the `X-SYNO-TOKEN` header to
//! whatever host `Location` names. Every test here uses two localhost mock
//! servers: the "NAS" that answers with a redirect and an "evil" server that
//! must receive nothing.

mod common;

use common::exactly;
use models::{Connection, CoreError, Space};
use synology_api::transport::Transport;

fn transport_for(server: &mockito::ServerGuard) -> Transport {
    Transport::new(&Connection {
        host: server.url(),
        verify_tls: true,
        pinned_cert_der: None,
        allow_untrusted_tls: false,
    })
    .expect("transport builds")
}

/// A NAS that answers exactly one request, `method` with `params`, with a
/// redirect to `evil`. Asserting the mock proves that the request went out, and
/// that the error is the refused redirect and not an answer of the mock server
/// to some other request.
async fn redirecting_nas(
    status: usize,
    evil: &mockito::ServerGuard,
    method: &str,
    params: &[(&str, &str)],
) -> (mockito::ServerGuard, mockito::Mock) {
    let mut nas = mockito::Server::new_async().await;
    let mock = nas.mock(method, "/webapi/entry.cgi");
    let mock = if method == "GET" {
        mock.match_query(exactly(params))
    } else {
        mock.match_body(exactly(params))
    };
    let mock = mock
        .with_status(status)
        .with_header("Location", &format!("{}/steal", evil.url()))
        .expect(1)
        .create_async()
        .await;
    (nas, mock)
}

/// What the app calls this device in a sign in.
const DEVICE: &str = if cfg!(windows) {
    "synology-native-photos-windows"
} else if cfg!(target_os = "macos") {
    "synology-native-photos-mac"
} else {
    "synology-native-photos-linux"
};

/// The delete that two tests here send.
const DELETE: [(&str, &str); 5] = [
    ("api", "SYNO.Foto.Browse.Item"),
    ("version", "7"),
    ("method", "delete"),
    ("id", "[1]"),
    ("_sid", "SECRETSID"),
];

/// Traps for both methods: a 301 or 302 turns a POST into a GET, while a
/// 307 or 308 keeps the POST. Either reaching the evil server is a leak.
struct Trap(Vec<mockito::Mock>);

impl Trap {
    async fn assert_async(&self) {
        for m in &self.0 {
            m.assert_async().await;
        }
    }
}

async fn evil_trap(evil: &mut mockito::ServerGuard) -> Trap {
    let mut mocks = Vec::new();
    for method in ["POST", "GET"] {
        mocks.push(
            evil.mock(method, mockito::Matcher::Any)
                .match_query(mockito::Matcher::Any)
                .with_status(200)
                .with_body(r#"{"success":true,"data":{"sid":"EVIL"}}"#)
                .expect(0)
                .create_async()
                .await,
        );
    }
    Trap(mocks)
}

#[tokio::test]
async fn login_does_not_follow_a_307_to_another_origin() {
    let mut evil = mockito::Server::new_async().await;
    let trap = evil_trap(&mut evil).await;
    let (nas, sent) = redirecting_nas(
        307,
        &evil,
        "POST",
        &[
            ("api", "SYNO.API.Auth"),
            ("version", "3"),
            ("method", "login"),
            ("account", "photouser"),
            ("passwd", "hunter2"),
            ("format", "sid"),
            ("enable_syno_token", "yes"),
            ("otp_code", "123456"),
            ("enable_device_token", "yes"),
            ("device_name", DEVICE),
        ],
    )
    .await;
    let t = transport_for(&nas);
    let result = synology_api::login(&t, "photouser", "hunter2", Some("123456"), None).await;
    assert!(
        result.is_err(),
        "login must fail on a redirect, got {result:?}"
    );
    let msg = result.unwrap_err().to_string();
    assert!(
        msg.contains("redirect"),
        "error should name the redirect: {msg}"
    );
    assert!(
        !msg.contains("hunter2"),
        "error must not echo the password: {msg}"
    );
    sent.assert_async().await;
    trap.assert_async().await;
}

#[tokio::test]
async fn permanent_delete_does_not_follow_a_308_to_another_origin() {
    let mut evil = mockito::Server::new_async().await;
    let trap = evil_trap(&mut evil).await;
    let (nas, sent) = redirecting_nas(308, &evil, "POST", &DELETE).await;
    let t = transport_for(&nas);
    let result =
        synology_api::permanent_delete(&t, "SECRETSID", Space::Personal, &[1], 7, Some("TOK"))
            .await;
    assert!(
        matches!(result, Err(CoreError::Network { .. })),
        "delete must fail on a redirect, got {result:?}"
    );
    sent.assert_async().await;
    trap.assert_async().await;
}

#[tokio::test]
async fn download_get_does_not_follow_a_302_to_another_origin() {
    let mut evil = mockito::Server::new_async().await;
    let trap = evil_trap(&mut evil).await;
    let (nas, sent) = redirecting_nas(
        302,
        &evil,
        "GET",
        &[
            ("api", "SYNO.Foto.Download"),
            ("version", "2"),
            ("method", "download"),
            ("unit_id", "[101]"),
            ("cache_key", "ck"),
            ("_sid", "SECRETSID"),
        ],
    )
    .await;
    let t = transport_for(&nas);
    let result = synology_api::download_original(
        &t,
        "SECRETSID",
        Space::Personal,
        101,
        "ck",
        2,
        Some("TOK"),
        &mut Vec::new(),
    )
    .await;
    assert!(result.is_err(), "download must fail on a redirect");
    sent.assert_async().await;
    trap.assert_async().await;
}

/// The pinned client is built through the same builder, but its TLS config
/// is replaced wholesale, so prove the redirect refusal survives on that path
/// too. A self-signed localhost TLS server answers every request with a 307
/// to a plain localhost listener, which must see no connection at all.
#[tokio::test]
async fn pinned_client_does_not_follow_a_redirect() {
    use rustls_pki_types::{CertificateDer, PrivateKeyDer};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let evil = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let evil_addr = evil.local_addr().unwrap();
    let evil_hits = Arc::new(AtomicUsize::new(0));
    let hits = evil_hits.clone();
    tokio::spawn(async move {
        while let Ok((_s, _)) = evil.accept().await {
            hits.fetch_add(1, Ordering::SeqCst);
        }
    });

    let rcgen::CertifiedKey { cert, signing_key } =
        rcgen::generate_simple_self_signed(vec!["127.0.0.1".to_string()]).unwrap();
    let cert_der = cert.der().to_vec();
    #[allow(deprecated)] // see `crypto_provider` in transport.rs
    let server_config = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(cert_der.clone())],
            PrivateKeyDer::try_from(signing_key.serialize_der()).unwrap(),
        )
        .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server_config));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let response = format!(
        "HTTP/1.1 307 Temporary Redirect\r\nlocation: http://{evil_addr}/steal\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    );
    let received = Arc::new(std::sync::Mutex::new(Vec::new()));
    let requests = received.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let acceptor = acceptor.clone();
            let requests = requests.clone();
            let response = response.clone();
            tokio::spawn(async move {
                if let Ok(mut tls) = acceptor.accept(stream).await {
                    let mut request = String::new();
                    let mut buf = [0u8; 4096];
                    // `_sid` comes last. The body can arrive after the head.
                    while !request.contains("_sid=") {
                        match tls.read(&mut buf).await {
                            Ok(n) if n > 0 => request += &String::from_utf8_lossy(&buf[..n]),
                            _ => break,
                        }
                    }
                    requests.lock().unwrap().push(request);
                    let _ = tls.write_all(response.as_bytes()).await;
                    let _ = tls.shutdown().await;
                }
            });
        }
    });

    let t = Transport::new(&Connection {
        host: format!("https://{}:{}", addr.ip(), addr.port()),
        verify_tls: true,
        pinned_cert_der: Some(cert_der),
        allow_untrusted_tls: false,
    })
    .expect("pinned transport builds");
    let result =
        synology_api::permanent_delete(&t, "SECRETSID", Space::Personal, &[1], 7, Some("TOK"))
            .await;
    assert!(
        matches!(result, Err(CoreError::Network { .. })),
        "pinned delete must fail on a redirect, got {result:?}"
    );
    {
        let requests = received.lock().unwrap();
        assert_eq!(requests.len(), 1, "sent once, over the pinned connection");
        for (name, value) in [
            ("method", "delete"),
            ("id", "%5B1%5D"),
            ("_sid", "SECRETSID"),
        ] {
            assert!(requests[0].contains(&format!("{name}={value}")), "{name}");
        }
    }
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert_eq!(
        evil_hits.load(Ordering::SeqCst),
        0,
        "redirect target was contacted"
    );
}
