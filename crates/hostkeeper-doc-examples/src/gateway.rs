//! The fake gateway the `hk` examples run against: an HTTPS server on 127.0.0.1, port 0, with a
//! certificate of a CA made for the run, that answers every request with HTTP 200 and the empty
//! message `{}` and records what it was sent. It is a stand-in for the coordinator's JSON gateway
//! (docs/gateway.md): `hk` makes one POST per call, so the server reads one request per
//! connection, and it stops when it is dropped.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::JoinHandle;
use std::time::Duration;

use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};

/// The answer to every request: the empty message, which is a valid reply of every method.
pub const ANSWER: &str = "{}";

/// The longest the server waits on a read of a connection.
const READ_BOUND: Duration = Duration::from_secs(60);

/// Why the fake gateway could not start.
#[derive(Debug, thiserror::Error)]
pub enum GatewayError {
    /// The CA or the server's certificate could not be made.
    #[error("cannot make the fake gateway's certificate: {0}")]
    Certificate(#[from] rcgen::Error),
    /// The TLS configuration was refused.
    #[error("cannot configure the fake gateway's TLS: {0}")]
    Tls(#[from] rustls::Error),
    /// The loopback listener could not be opened.
    #[error("cannot listen on 127.0.0.1: {0}")]
    Listen(#[from] io::Error),
}

/// One request the fake gateway answered: its method, its target (path and query) and its body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    /// The HTTP method.
    pub method: String,
    /// The request target.
    pub target: String,
    /// The body, as sent.
    pub body: Vec<u8>,
}

/// The running fake gateway.
pub struct Gateway {
    /// The port it listens on, on 127.0.0.1.
    pub port: u16,
    /// The PEM of the CA its certificate chains to, for `hk --ca-file`.
    pub ca_pem: String,
    seen: Arc<Mutex<Vec<Seen>>>,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

/// Reads one request from `stream`: its head up to the blank line, then `Content-Length` bytes
/// of body. `None` for a connection that closed or broke before a whole request.
fn read_request(stream: &mut impl Read) -> Option<Seen> {
    let mut bytes = Vec::new();
    let mut chunk = [0_u8; 4096];
    let split = loop {
        if let Some(at) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
            break at;
        }
        let n = stream.read(&mut chunk).ok().filter(|n| *n > 0)?;
        bytes.extend_from_slice(&chunk[..n]);
    };
    let head = String::from_utf8_lossy(&bytes[..split]).into_owned();
    let mut body = bytes[split + 4..].to_vec();
    let mut lines = head.lines();
    let mut start = lines.next()?.split(' ');
    let method = start.next()?.to_owned();
    let target = start.next()?.to_owned();
    let length = lines
        .filter_map(|l| l.split_once(':'))
        .find(|(name, _)| name.trim().eq_ignore_ascii_case("content-length"))
        .and_then(|(_, value)| value.trim().parse::<usize>().ok())
        .unwrap_or(0);
    while body.len() < length {
        let n = stream.read(&mut chunk).ok().filter(|n| *n > 0)?;
        body.extend_from_slice(&chunk[..n]);
    }
    Some(Seen {
        method,
        target,
        body,
    })
}

/// Answers the one request of `stream` with [`ANSWER`] and records it in `seen`; `None` when the
/// connection gave no whole request.
fn answer(
    config: &Arc<rustls::ServerConfig>,
    stream: TcpStream,
    seen: &Mutex<Vec<Seen>>,
) -> Option<()> {
    // A bound on a client that connects and sends nothing, so the server's thread, and the drop
    // that joins it, never wait on it for good. No check depends on it.
    stream.set_read_timeout(Some(READ_BOUND)).ok()?;
    let conn = rustls::ServerConnection::new(Arc::clone(config)).ok()?;
    let mut tls = rustls::StreamOwned::new(conn, stream);
    let request = read_request(&mut tls)?;
    // Recorded before it is answered, so a run that reads the record once `hk` returns sees it.
    seen.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .push(request);
    let reply = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{ANSWER}",
        ANSWER.len()
    );
    // A client that went away has its answer or needs none.
    let _ = tls.write_all(reply.as_bytes());
    tls.conn.send_close_notify();
    let _ = tls.flush();
    Some(())
}

impl Gateway {
    /// Starts the fake gateway on 127.0.0.1, port 0, with a CA and certificate of its own.
    ///
    /// # Errors
    /// [`GatewayError`]: the certificate, the TLS configuration or the listener.
    pub fn start() -> Result<Gateway, GatewayError> {
        let mut ca_params = rcgen::CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
        let ca = rcgen::CertifiedIssuer::self_signed(ca_params, rcgen::KeyPair::generate()?)?;
        let key = rcgen::KeyPair::generate()?;
        let cert =
            rcgen::CertificateParams::new(vec!["127.0.0.1".to_owned()])?.signed_by(&key, &*ca)?;
        let chain = vec![CertificateDer::from(cert.der().to_vec())];
        let private = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der()));
        let builder = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ));
        let builder = builder.with_safe_default_protocol_versions()?;
        let builder = builder.with_no_client_auth();
        let config = builder.with_single_cert(chain, private)?;
        let config = Arc::new(config);
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let port = listener.local_addr()?.port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let (record, stopped) = (Arc::clone(&seen), Arc::clone(&stop));
        let thread = std::thread::spawn(move || {
            // A connection that failed to be accepted is no request.
            for stream in listener.incoming().flatten() {
                if stopped.load(Ordering::SeqCst) {
                    break;
                }
                // A connection that gave no whole request has no answer to wait for.
                let _ = answer(&config, stream, &record);
            }
        });
        Ok(Gateway {
            port,
            ca_pem: ca.pem(),
            seen,
            stop,
            thread: Some(thread),
        })
    }

    /// Every request answered so far, in order.
    #[must_use]
    pub fn seen(&self) -> Vec<Seen> {
        self.seen
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

impl Drop for Gateway {
    /// Stops the server: the flag, then one connection of its own to wake the accept.
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // A listener that is already gone needs no waking.
        let _ = TcpStream::connect(("127.0.0.1", self.port));
        // The thread is taken once, here; a thread that panicked has nothing more to stop.
        let _ = self.thread.take().map(JoinHandle::join);
    }
}
