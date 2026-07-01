use std::{future::Future, sync::Arc};

use anyhow::Context;
use fastwebsockets::{handshake, WebSocket};
use hyper::{
    header::{CONNECTION, HOST, SEC_WEBSOCKET_KEY, SEC_WEBSOCKET_VERSION, UPGRADE},
    rt::Executor,
    upgrade::Upgraded,
    Request,
};
use hyper_util::rt::TokioIo;
use log::{debug, info};
use tokio::{net::TcpStream, task};
use tokio_rustls::{
    rustls::{
        pki_types::{CertificateDer, ServerName},
        ClientConfig, RootCertStore,
    },
    TlsConnector,
};

/// A tokio executor for hyper
struct TokioExecutor;

impl<Fut> Executor<Fut> for TokioExecutor
where
    Fut: Future + Send + 'static,
    Fut::Output: Send + 'static,
{
    fn execute(&self, fut: Fut) {
        task::spawn(fut);
    }
}

// TODO perf: use the zstd-compressed jetstream
/// Connect to a websocket server
pub async fn connect_tls(
    host: &String,
    certificate: &String,
    cursor: Option<u64>,
) -> anyhow::Result<WebSocket<TokioIo<Upgraded>>> {
    // prepare tls store
    debug!(target: "indexer", "Creating tls store for certificate: {}", certificate);
    let mut tls_store = RootCertStore::empty();

    // Load the PEM file. It may be a single root certificate (original default,
    // ISRG_Root_X1.pem) OR a full CA bundle (e.g. /etc/ssl/certs/ca-bundle.crt
    // on NixOS, which has hundreds of concatenated PEM blocks). We parse every
    // certificate in the file and add them all to the root store.
    let cert_bytes = std::fs::read(certificate)
        .with_context(|| format!("Unable to read certificate file: {}", certificate))?;
    let certs: Vec<CertificateDer> = rustls_pemfile::certs(&mut cert_bytes.as_slice())
        .collect::<Result<_, _>>()
        .with_context(|| format!("Unable to parse certificates from: {}", certificate))?;
    if certs.is_empty() {
        anyhow::bail!("No certificates found in: {}", certificate);
    }
    let (added, ignored) = tls_store.add_parsable_certificates(certs);
    if ignored > 0 {
        debug!(target: "indexer", "TLS store: added {} root certs, ignored {} unparseable", added, ignored);
    }

    // create tcp connection to server
    debug!(target: "indexer", "Connecting to: {}", host);
    let addr = format!("{}:443", host);
    let tcp_stream = TcpStream::connect(&addr)
        .await
        .with_context(|| format!("Unable to open tcp connection to: {}", addr))?;

    // encrypt the tcp stream with tls
    debug!(target: "indexer", "Establishing tls connection to: {}", host);
    let tls_config = ClientConfig::builder()
        .with_root_certificates(tls_store)
        .with_no_client_auth();
    let connector = TlsConnector::from(Arc::new(tls_config));
    let tls_domain = ServerName::try_from(host.clone())
        .with_context(|| format!("Invalid dns name: {}", host))?;
    let tls_stream = connector
        .connect(tls_domain, tcp_stream)
        .await
        .with_context(|| format!("Unable to establish tls connection to: {}", host))?;

    // build uri
    let uri = format!(
        "wss://{}/subscribe?maxMessageSizeBytes=1048576{}",
        host,
        cursor.map_or_else(|| String::new(), |c| format!("&cursor={}", c))
    );
    info!(target: "indexer", "Connecting to {}", uri);

    // upgrade the connection to a websocket
    debug!(target: "indexer", "Upgrading connection to websocket: {}", &uri);
    let req = Request::builder()
        .method("GET")
        .uri(&uri)
        .header(HOST, host)
        .header(UPGRADE, "websocket")
        .header(CONNECTION, "upgrade")
        .header(SEC_WEBSOCKET_KEY, handshake::generate_key())
        .header(SEC_WEBSOCKET_VERSION, "13")
        .body(String::new())
        .with_context(|| format!("Unable to build websocket upgrade request for: {}", uri))?;

    let (ws, _) = handshake::client(&TokioExecutor, req, tls_stream)
        .await
        .with_context(|| format!("Unable to upgrade connection to websocket: {}", uri))?;

    Ok(ws)
}
