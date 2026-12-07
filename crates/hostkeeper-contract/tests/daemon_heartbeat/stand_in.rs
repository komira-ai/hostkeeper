//! The stand-in coordinator: a TLS server of the test's own on a loopback socket of port 0, asking
//! for a client certificate of the test CA, that answers the two routes a daemon heartbeats over
//! and keeps every heartbeat it was sent, as the daemon sent it.
//!
//! - HTTP/1.1 `POST /v1/heartbeat`, the JSON route every coordinator serves, answered with a
//!   reply of `nothing`;
//! - gRPC `/hostkeeper.agent.v1.Coordinator/Heartbeat` over HTTP/2, served by the generated
//!   tonic service of `hostkeeper-proto`, answered with an empty response.
//!
//! The reply advertises `grpc-v1` or not ([`Advertise`]): the daemon's first heartbeat goes over
//! JSON, and the next goes over gRPC when the reply said it could. A heartbeat is kept before its
//! reply is written, so a test that has seen the daemon's beat come back has the beat here.
//!
//! Nothing of the coordinator crate is used: the server's TLS is rustls over the test CA, and the
//! connection of each route is hyper's.

use std::convert::Infallible;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex, PoisonError};

use bytes::Bytes;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_server::{Coordinator, CoordinatorServer};
use hostkeeper_proto::hostkeeper::agent::v1::{
    EnrollRequest, EnrollResponse, HeartbeatRequest, HeartbeatResponse, PollRequest, PollResponse,
    RenewRequest, RenewResponse,
};
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::header::CONTENT_TYPE;
use hyper::server::conn::{http1, http2};
use hyper::service::service_fn;
use hyper::{Method, Request as HttpRequest, Response as HttpResponse, StatusCode};
use hyper_util::rt::{TokioExecutor, TokioIo};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::server::WebPkiClientVerifier;
use rustls::{RootCertStore, ServerConfig};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::TlsAcceptor;
use tonic::codegen::Service;
use tonic::{Request, Response, Status};

use crate::pki::{self, Ca, Leaf};

/// The path of the JSON route.
const JSON_PATH: &str = "/v1/heartbeat";

/// What the stand-in's replies say of gRPC.
#[derive(Clone, Copy, Debug)]
pub enum Advertise {
    /// The replies list `grpc-v1`: the daemon's next heartbeat goes over gRPC.
    Grpc,
    /// The replies list no feature: every heartbeat goes over JSON.
    JsonOnly,
}

/// The route a heartbeat came in over.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    Json,
    Grpc,
}

/// A heartbeat, as the daemon sent it.
#[derive(Clone, Debug)]
pub enum Said {
    /// The body of the JSON route.
    Json(serde_json::Value),
    /// The request of the gRPC route.
    Grpc(Box<HeartbeatRequest>),
}

/// One heartbeat the stand-in answered.
#[derive(Clone, Debug)]
pub struct Heard {
    pub route: Route,
    /// The address of the stand-in the daemon connected to.
    pub dialed: SocketAddr,
    pub said: Said,
}

struct Shared {
    heard: Mutex<Vec<Heard>>,
    advertise: Advertise,
}

impl Shared {
    fn hear(&self, route: Route, dialed: SocketAddr, said: Said) {
        self.heard
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(Heard {
                route,
                dialed,
                said,
            });
    }

    /// The JSON route's reply: nothing to do, and the features the stand-in serves.
    fn json_reply(&self) -> &'static str {
        match self.advertise {
            Advertise::Grpc => r#"{"reply":"nothing","features":["grpc-v1"]}"#,
            Advertise::JsonOnly => r#"{"reply":"nothing"}"#,
        }
    }

    /// The features of the gRPC route's response.
    fn features(&self) -> Vec<String> {
        match self.advertise {
            Advertise::Grpc => vec!["grpc-v1".to_owned()],
            Advertise::JsonOnly => Vec::new(),
        }
    }
}

/// The stand-in coordinator, serving on a runtime of its own for as long as it lives.
pub struct StandIn {
    addr: SocketAddr,
    shared: Arc<Shared>,
    _runtime: tokio::runtime::Runtime,
}

impl StandIn {
    /// A stand-in serving a certificate of `ca` for [`pki::COORDINATOR_NAME`] and asking for a client
    /// certificate of `ca`, on a loopback socket the system chose.
    pub fn start(ca: &Ca, advertise: Advertise) -> StandIn {
        let config = server_config(&pki::server(ca), ca);
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("a runtime");
        let listener = runtime
            .block_on(TcpListener::bind("127.0.0.1:0"))
            .expect("a loopback socket");
        let addr = listener.local_addr().expect("its address");
        let shared = Arc::new(Shared {
            heard: Mutex::new(Vec::new()),
            advertise,
        });
        runtime.spawn(accept(listener, config, Arc::clone(&shared)));
        StandIn {
            addr,
            shared,
            _runtime: runtime,
        }
    }

    /// The address the stand-in listens on.
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// The heartbeats answered so far, in the order they came in.
    pub fn heard(&self) -> Vec<Heard> {
        self.shared
            .heard
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

/// The TLS configuration of the stand-in: `leaf` as its certificate, a client certificate of
/// `client_ca` required, and ALPN `h2` before `http/1.1`.
fn server_config(leaf: &Leaf, client_ca: &Ca) -> Arc<ServerConfig> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut roots = RootCertStore::empty();
    roots
        .add(CertificateDer::from(client_ca.der.clone()))
        .expect("a client CA");
    let verifier = WebPkiClientVerifier::builder_with_provider(Arc::new(roots), provider.clone())
        .build()
        .expect("a client verifier");
    let chain: Vec<CertificateDer<'static>> =
        CertificateDer::pem_slice_iter(leaf.cert_pem.as_bytes())
            .collect::<Result<_, _>>()
            .expect("the server chain");
    let key = PrivateKeyDer::from_pem_slice(leaf.key_pem.as_bytes()).expect("the server key");
    let mut config = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("versions")
        .with_client_cert_verifier(verifier)
        .with_single_cert(chain, key)
        .expect("a server configuration");
    config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    Arc::new(config)
}

/// Takes connections until the runtime ends, each on a task of its own.
async fn accept(listener: TcpListener, config: Arc<ServerConfig>, shared: Arc<Shared>) {
    let acceptor = TlsAcceptor::from(config);
    let listening = listener.local_addr().expect("its address");
    while let Ok((stream, _)) = listener.accept().await {
        let dialed = stream.local_addr().unwrap_or(listening);
        tokio::spawn(serve(acceptor.clone(), stream, dialed, Arc::clone(&shared)));
    }
}

/// One connection: its TLS handshake, then HTTP/2 when it settled on `h2` and HTTP/1.1 otherwise.
/// A client that fails the handshake (no certificate of the CA, a name the certificate is not
/// for) is dropped, and nothing of it is kept.
async fn serve(acceptor: TlsAcceptor, stream: TcpStream, dialed: SocketAddr, shared: Arc<Shared>) {
    let Ok(tls) = acceptor.accept(stream).await else {
        return;
    };
    let h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2".as_slice());
    let io = TokioIo::new(tls);
    if h2 {
        let server = CoordinatorServer::new(Agent { shared, dialed });
        let service = service_fn(move |request: HttpRequest<Incoming>| {
            let mut server = server.clone();
            async move {
                let Ok(()) = std::future::poll_fn(|cx| {
                    Service::<HttpRequest<Incoming>>::poll_ready(&mut server, cx)
                })
                .await;
                server.call(request).await
            }
        });
        let _ = http2::Builder::new(TokioExecutor::new())
            .serve_connection(io, service)
            .await;
    } else {
        let service = service_fn(move |request| json_route(Arc::clone(&shared), dialed, request));
        let _ = http1::Builder::new().serve_connection(io, service).await;
    }
}

/// The JSON route: a `POST` of a JSON body to [`JSON_PATH`] is kept and answered; anything else
/// is a 404.
async fn json_route(
    shared: Arc<Shared>,
    dialed: SocketAddr,
    request: HttpRequest<Incoming>,
) -> Result<HttpResponse<Full<Bytes>>, Infallible> {
    let (parts, body) = request.into_parts();
    let bytes = body
        .collect()
        .await
        .map(|collected| collected.to_bytes())
        .unwrap_or_default();
    let (status, text) = match (
        &parts.method,
        parts.uri.path(),
        serde_json::from_slice::<serde_json::Value>(&bytes),
    ) {
        (&Method::POST, JSON_PATH, Ok(said)) => {
            shared.hear(Route::Json, dialed, Said::Json(said));
            (StatusCode::OK, shared.json_reply())
        }
        _ => (StatusCode::NOT_FOUND, r#"{"error":"not_found"}"#),
    };
    Ok(HttpResponse::builder()
        .status(status)
        .header(CONTENT_TYPE, "application/json")
        .body(Full::new(Bytes::from_static(text.as_bytes())))
        .expect("a response"))
}

/// The gRPC service of one connection: it keeps each heartbeat and answers it with the features
/// the stand-in advertises, and serves nothing else of the coordinator's service.
struct Agent {
    shared: Arc<Shared>,
    dialed: SocketAddr,
}

#[tonic::async_trait]
impl Coordinator for Agent {
    async fn heartbeat(
        &self,
        request: Request<HeartbeatRequest>,
    ) -> Result<Response<HeartbeatResponse>, Status> {
        self.shared.hear(
            Route::Grpc,
            self.dialed,
            Said::Grpc(Box::new(request.into_inner())),
        );
        Ok(Response::new(HeartbeatResponse {
            features: self.shared.features(),
            ..HeartbeatResponse::default()
        }))
    }

    async fn enroll(
        &self,
        _request: Request<EnrollRequest>,
    ) -> Result<Response<EnrollResponse>, Status> {
        Err(Status::unimplemented("the stand-in serves heartbeats only"))
    }

    async fn poll(&self, _request: Request<PollRequest>) -> Result<Response<PollResponse>, Status> {
        Err(Status::unimplemented("the stand-in serves heartbeats only"))
    }

    async fn renew(
        &self,
        _request: Request<RenewRequest>,
    ) -> Result<Response<RenewResponse>, Status> {
        Err(Status::unimplemented("the stand-in serves heartbeats only"))
    }
}
