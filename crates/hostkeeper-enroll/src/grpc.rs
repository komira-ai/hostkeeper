//! [`GrpcEnroll`]: the [`CoordinatorEnroll`] port over gRPC with TLS, to the coordinator's
//! `Enroll`, `Poll` and `Renew` (`hostkeeper.agent.v1.Coordinator`).
//!
//! Every connection goes through the [`SecureDial`] the client was given, which dials the
//! coordinator's addresses in turn and hands back a stream whose TLS handshake completed, the
//! coordinator's certificate checked against its name whatever address answered: in the daemon,
//! the heartbeat's own dialer over the coordinator's reach (the addresses its name looks up to,
//! the one last reached, the daemon config's `coordinator_ip`), so enrollment reaches the
//! coordinator wherever a heartbeat would. Which coordinator it talks to is decided in two steps:
//!
//! 1. [`CoordinatorEnroll::presented_ca_der`] runs a TLS handshake that sends no application data
//!    (`probe.rs`), whose verifier takes a chain only when the CA it ends in has the pinned
//!    `ca_sha256` and the coordinator's certificate chains to that CA for the coordinator's
//!    name; an address whose chain is refused passes to the next. It returns that CA, which the
//!    enroller compares with the pin again. When no address presented such a chain but one
//!    presented a chain that ends in another CA, it returns that CA, which the enroller refuses,
//!    and trusts nothing.
//! 2. Every call after it opens a new connection whose TLS trusts that CA alone, so a coordinator
//!    whose chain does not end in it fails the handshake and receives nothing. A call made before
//!    the first successful probe, or after a failed one, sends nothing.
//!
//! `Enroll` and `Poll` present no client certificate: the host has none yet. `Renew` presents the
//! host's current certificate and key, read from the files of [`CurrentPaths`] when it is called
//! (the certificate as PEM, the key as the PKCS#8 DER the store keeps).
//!
//! The port is synchronous, so a [`GrpcEnroll`] owns a Tokio runtime on the current thread and
//! blocks on it for each call. It must not be called, or dropped, from inside a Tokio runtime.
//!
//! `convert.rs` turns the messages into the port's types and back.

mod convert;
mod probe;
#[cfg(test)]
mod probe_tests;
#[cfg(test)]
mod server;
#[cfg(test)]
mod tests;

use std::future::Future;
use std::io;
use std::path::Path;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use hostkeeper_config::daemon::Sha256Hex;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_client::CoordinatorClient;
use hyper_util::rt::TokioIo;
use rustls::crypto::CryptoProvider;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, TrustAnchor};
use rustls::{ClientConfig, ConfigBuilder, RootCertStore, WantsVerifier};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::runtime::Runtime;
use tonic::codegen::http::Uri;
use tonic::transport::{Channel, Endpoint};

use crate::store::CurrentPaths;
use crate::verify::sha256_hex;
use crate::wire::{
    CoordinatorEnroll, EnrollAnswer, EnrollRequest, Poll, PollAnswer, RenewAnswer, RenewRequest,
    TransportError,
};

/// A byte stream to the coordinator whose TLS handshake has completed.
pub trait Secured: AsyncRead + AsyncWrite + Send + Unpin {}

impl<T: AsyncRead + AsyncWrite + Send + Unpin + ?Sized> Secured for T {}

/// The connection a [`SecureDial`] is making.
pub type Securing<'a> =
    Pin<Box<dyn Future<Output = Result<Box<dyn Secured>, TransportError>> + Send + 'a>>;

/// How [`GrpcEnroll`] reaches the coordinator: one connection per call.
pub trait SecureDial: Send + Sync {
    /// A stream to the coordinator whose TLS handshake under `config` completed, the
    /// coordinator's certificate checked against its name (never an address): its addresses
    /// dialed in turn until one completes the handshake, each within a share of `bound`.
    /// Nothing is sent on it before it is handed back.
    ///
    /// # Errors
    /// No address completed the handshake; why, for the error of the call.
    fn secure(&self, config: Arc<ClientConfig>, bound: Duration) -> Securing<'_>;
}

/// Why a [`GrpcEnroll`] could not be made.
#[derive(Debug, thiserror::Error)]
pub enum GrpcError {
    #[error(
        "the coordinator endpoint {0:?} is not host:port, or an https:// URL of a host with an optional port, with a DNS name or an IP address as the host"
    )]
    Endpoint(String),
    #[error("cannot start the runtime of the coordinator client: {0}")]
    Runtime(std::io::Error),
}

/// The protocol every call's TLS offers in ALPN: HTTP/2.
const H2: &[u8] = b"h2";

/// The port of an `https://` URL that names none.
const HTTPS_PORT: u16 = 443;

/// The coordinator's address, as the requests name it.
#[derive(Debug)]
struct Target {
    /// The origin of the requests: `http://` and the host and the port, the TLS being the
    /// dial's.
    origin: Uri,
    /// `host:port`, for messages.
    shown: String,
}

impl Target {
    fn parse(text: &str) -> Result<Target, GrpcError> {
        let bad = || GrpcError::Endpoint(text.to_owned());
        let url = text.strip_prefix("https://");
        let uri = format!("https://{}", url.unwrap_or(text))
            .parse::<Uri>()
            .map_err(|_| bad())?;
        // Nothing but the host and the port: no user, path or query. An `https://` URL that names
        // no port names 443, as the daemon config's `coordinator` may; a bare `host:port` must
        // name its port.
        let written = uri.port().map(|port| format!(":{port}"));
        let (shown_host, port) = uri
            .host()
            .zip(uri.port_u16().or(url.map(|_| HTTPS_PORT)))
            .filter(|(host, _)| {
                uri.to_string() == format!("https://{host}{}/", written.as_deref().unwrap_or(""))
            })
            .ok_or_else(bad)?;
        let shown = format!("{shown_host}:{port}");
        let host = shown_host.trim_start_matches('[').trim_end_matches(']');
        rustls::pki_types::ServerName::try_from(host).map_err(|_| bad())?;
        let origin = format!("http://{shown}")
            .parse::<Uri>()
            .map_err(|_| bad())?;
        Ok(Target { origin, shown })
    }
}

/// The coordinator's enrollment API over gRPC with TLS; see the module documentation.
pub struct GrpcEnroll {
    runtime: Runtime,
    target: Target,
    dial: Arc<dyn SecureDial>,
    /// The pinned `ca_sha256`, which the probe's verifier takes a chain's CA by.
    pin: Sha256Hex,
    current: CurrentPaths,
    /// Bounds the dial and handshake of every connection, shared by the addresses tried, and
    /// each call.
    timeout: Duration,
    /// The CA the last probe returned, which every call's TLS trusts alone.
    trusted: Option<Vec<TrustAnchor<'static>>>,
}

impl std::fmt::Debug for GrpcEnroll {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GrpcEnroll")
            .field("target", &self.target)
            .field("pin", &self.pin)
            .field("timeout", &self.timeout)
            .finish_non_exhaustive()
    }
}

impl GrpcEnroll {
    /// A client of the coordinator at `endpoint`, dialed through `dial`: `endpoint` is
    /// `host:port`, or an `https://` URL of a host with an optional port (443 when it names
    /// none), the host a DNS name or an IP address, and names the coordinator in the requests and
    /// the messages. The probe takes the chain of a CA whose SHA-256 is `pin`. `current` names the
    /// files of the host's current certificate and key, which `Renew` presents. `timeout` bounds
    /// the dial and handshake of every connection and every call. Nothing is connected until
    /// [`CoordinatorEnroll::presented_ca_der`].
    pub fn new(
        endpoint: &str,
        dial: Arc<dyn SecureDial>,
        pin: Sha256Hex,
        current: CurrentPaths,
        timeout: Duration,
    ) -> Result<GrpcEnroll, GrpcError> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
        GrpcEnroll::with_runtime(runtime, endpoint, dial, pin, current, timeout)
    }

    /// [`GrpcEnroll::new`] with the result of making the runtime given.
    fn with_runtime(
        runtime: io::Result<Runtime>,
        endpoint: &str,
        dial: Arc<dyn SecureDial>,
        pin: Sha256Hex,
        current: CurrentPaths,
        timeout: Duration,
    ) -> Result<GrpcEnroll, GrpcError> {
        let target = Target::parse(endpoint)?;
        Ok(GrpcEnroll {
            runtime: runtime.map_err(GrpcError::Runtime)?,
            target,
            dial,
            pin,
            current,
            timeout,
            trusted: None,
        })
    }

    /// The TLS configuration of a call: the probed CA as the only root, HTTP/2, and the host's
    /// certificate and key when `identity` names their files.
    fn call_config(&self, identity: Option<&CurrentPaths>) -> Result<ClientConfig, TransportError> {
        let anchors = self.trusted.as_ref().ok_or_else(|| {
            TransportError(
                "the coordinator's CA has not been read: presented_ca_der comes first".to_owned(),
            )
        })?;
        let roots = RootCertStore {
            roots: anchors.clone(),
        };
        let shown = &self.target.shown;
        let builder = tls_builder(shown, provider())?.with_root_certificates(roots);
        let mut config = match identity {
            Some(paths) => {
                let (chain, key) = read_identity(paths)?;
                builder
                    .with_client_auth_cert(chain, key)
                    .map_err(unusable(shown))?
            }
            None => builder.with_no_client_auth(),
        };
        config.alpn_protocols = vec![H2.to_vec()];
        Ok(config)
    }

    /// A client over a new connection whose TLS is [`GrpcEnroll::call_config`]'s.
    fn client(
        &self,
        identity: Option<&CurrentPaths>,
    ) -> Result<CoordinatorClient<Channel>, TransportError> {
        let config = Arc::new(self.call_config(identity)?);
        let shown = &self.target.shown;
        let channel = self.runtime.block_on(async {
            let stream = self
                .dial
                .secure(config, self.timeout)
                .await
                .map_err(|e| TransportError(format!("cannot connect to {shown}: {}", e.0)))?;
            let mut stream = Some(TokioIo::new(stream));
            let connector = tower::service_fn(move |_: Uri| {
                let stream = stream.take();
                async move { stream.ok_or_else(|| io::Error::other("the connection was used")) }
            });
            Endpoint::from(self.target.origin.clone())
                .timeout(self.timeout)
                .connect_with_connector(connector)
                .await
                .map_err(|e| TransportError(format!("cannot connect to {shown}: {}", describe(&e))))
        })?;
        Ok(CoordinatorClient::new(channel))
    }
}

/// The crypto of every TLS configuration of the client: ring's.
fn provider() -> Arc<CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

/// The start of a TLS configuration of the client to the coordinator `shown`: `provider`'s
/// crypto and its safe protocol versions.
fn tls_builder(
    shown: &str,
    provider: Arc<CryptoProvider>,
) -> Result<ConfigBuilder<ClientConfig, WantsVerifier>, TransportError> {
    ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(unusable(shown))
}

/// The error of a TLS configuration of the client to the coordinator `shown` that cannot be
/// made.
fn unusable(shown: &str) -> impl Fn(rustls::Error) -> TransportError + '_ {
    move |e| TransportError(format!("cannot set up TLS for {shown}: {e}"))
}

/// `error` and its causes, from the outermost, separated by `: `.
fn describe(error: &dyn std::error::Error) -> String {
    let mut text = error.to_string();
    let mut cause = error.source();
    while let Some(next) = cause {
        text.push_str(": ");
        text.push_str(&next.to_string());
        cause = next.source();
    }
    text
}

/// The client certificate chain and key in the files `paths` names. The store keeps the
/// certificate as PEM and the key as PKCS#8 DER.
fn read_identity(
    paths: &CurrentPaths,
) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>), TransportError> {
    let read = |what: &str, path: &Path| {
        std::fs::read(path)
            .map_err(|e| TransportError(format!("cannot read {what} {}: {e}", path.display())))
    };
    let cert = read("the host certificate", &paths.cert)?;
    let key = read("the host key", &paths.key)?;
    let chain = CertificateDer::pem_slice_iter(&cert)
        .filter_map(Result::ok)
        .collect();
    Ok((chain, PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key))))
}

/// The last certificate of `chain` (the CA it ends in) as DER, and the trust anchors of that
/// certificate alone.
fn trust_only_last(
    chain: Vec<CertificateDer<'static>>,
) -> Result<(Vec<u8>, Vec<TrustAnchor<'static>>), TransportError> {
    let ca = chain
        .last()
        .ok_or_else(|| TransportError("the coordinator presented no certificate".to_owned()))?;
    let mut roots = RootCertStore::empty();
    roots.add(ca.clone()).map_err(|e| {
        TransportError(format!(
            "the last certificate the coordinator presented is not a CA certificate this daemon can use: {e}"
        ))
    })?;
    Ok((ca.to_vec(), roots.roots))
}

impl CoordinatorEnroll for GrpcEnroll {
    fn presented_ca_der(&mut self) -> Result<Vec<u8>, TransportError> {
        self.trusted = None;
        let provider = provider();
        let builder = tls_builder(&self.target.shown, Arc::clone(&provider))?;
        let (config, seen) = probe::config(&self.pin, provider, builder);
        // The stream is dropped unused: nothing is sent to what answered.
        let reached = self
            .runtime
            .block_on(self.dial.secure(Arc::new(config), self.timeout))
            .map(drop);
        let seen = seen.take();
        let ca = seen
            .pinned
            .filter(|_| reached.is_ok())
            .or(seen.other)
            .ok_or_else(|| {
                TransportError(format!(
                    "cannot read the CA of {}: {}",
                    self.target.shown,
                    reached.err().map(|e| e.0).unwrap_or_default()
                ))
            })?;
        if sha256_hex(&ca) != self.pin.as_str() {
            return Ok(ca);
        }
        let (der, anchors) = trust_only_last(vec![CertificateDer::from(ca)])?;
        self.trusted = Some(anchors);
        Ok(der)
    }

    fn enroll(&mut self, request: &EnrollRequest) -> Result<EnrollAnswer, TransportError> {
        let mut client = self.client(None)?;
        let reply = self
            .runtime
            .block_on(client.enroll(convert::enroll_request(request)))
            .map_err(|status| convert::status_error("Enroll", &status))?;
        convert::enroll_answer(reply.into_inner())
    }

    fn poll(&mut self, poll: &Poll) -> Result<PollAnswer, TransportError> {
        let mut client = self.client(None)?;
        let reply = self
            .runtime
            .block_on(client.poll(convert::poll_request(poll)))
            .map_err(|status| convert::status_error("Poll", &status))?;
        convert::poll_answer(reply.into_inner())
    }

    fn renew(&mut self, request: &RenewRequest) -> Result<RenewAnswer, TransportError> {
        let mut client = self.client(Some(&self.current))?;
        let reply = self
            .runtime
            .block_on(client.renew(convert::renew_request(request)));
        convert::renew_answer(reply, &request.host_id)
    }
}
