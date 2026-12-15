//! The stand-in gateway: an HTTPS server on 127.0.0.1, port 0, with a certificate of a CA made at
//! run time, that answers `hk`'s POSTs of JSON as the coordinator's gateway would and records
//! each. The hostkeeper testkit has no gateway of its own (`hk`'s tests keep theirs in its test
//! binary), so this is the smallest one the cases need: one request per connection, read to its
//! `Content-Length`, and a canned answer by path.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject as _};

/// The path of `Releases.Converge`, a read.
pub const CONVERGE: &str = "/hostkeeper.operator.v1.Releases/Converge";
/// The path of `Releases.SetDesired`, a write.
pub const SET_DESIRED: &str = "/hostkeeper.operator.v1.Releases/SetDesired";
/// What the gateway answers `Releases.Converge`.
pub const CONVERGE_ANSWER: &str =
    r#"{"convergence":{"desired":"1.4.0","state":"CONVERGENCE_STATE_CONVERGED"}}"#;
/// What the gateway answers `Releases.SetDesired`.
pub const SET_DESIRED_ANSWER: &str = r#"{"desired":{"version":"1.2.3"}}"#;
/// What the gateway answers any other path.
const NOT_FOUND: &str = r#"{"code":"NOT_FOUND","reason":"no_such_method"}"#;

/// One request the gateway answered.
#[derive(Debug, Clone)]
pub struct Seen {
    /// The path.
    pub target: String,
    /// The value of the `Authorization` header.
    pub authorization: Option<String>,
    /// The body.
    pub body: Vec<u8>,
}

/// The running gateway.
pub struct Gateway {
    /// Its port on 127.0.0.1.
    pub port: u16,
    /// The CA its certificate chains to, PEM.
    pub ca_pem: String,
    seen: Arc<Mutex<Vec<Seen>>>,
}

impl Gateway {
    /// A gateway on a thread of its own, answering until the program ends.
    pub fn start() -> Result<Gateway, String> {
        let pki = Pki::new()?;
        let config = pki.server_config()?;
        let listener =
            TcpListener::bind("127.0.0.1:0").map_err(|e| format!("a loopback listener: {e}"))?;
        let port = listener
            .local_addr()
            .map_err(|e| format!("the listener's address: {e}"))?
            .port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let record = Arc::clone(&seen);
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { continue };
                let Ok(conn) = rustls::ServerConnection::new(Arc::clone(&config)) else {
                    continue;
                };
                let mut tls = rustls::StreamOwned::new(conn, stream);
                let Some(seen) = read_request(&mut tls) else {
                    continue;
                };
                let (status, body) = match seen.target.as_str() {
                    CONVERGE => (200, CONVERGE_ANSWER),
                    SET_DESIRED => (200, SET_DESIRED_ANSWER),
                    _ => (404, NOT_FOUND),
                };
                // Recorded before it is answered, so a case that reads the record after the
                // call's answer sees it.
                if let Ok(mut all) = record.lock() {
                    all.push(seen);
                }
                let out = format!(
                    "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = tls.write_all(out.as_bytes());
                tls.conn.send_close_notify();
                let _ = tls.flush();
            }
        });
        Ok(Gateway {
            port,
            ca_pem: pki.ca_pem,
            seen,
        })
    }

    /// The requests answered since the last `take`, which it forgets.
    pub fn take(&self) -> Vec<Seen> {
        self.seen
            .lock()
            .map(|mut all| std::mem::take(&mut *all))
            .unwrap_or_default()
    }
}

/// Reads one request: its head up to the blank line, then `Content-Length` bytes of body.
fn read_request(stream: &mut impl Read) -> Option<Seen> {
    let mut bytes = Vec::new();
    let mut chunk = [0_u8; 4096];
    let split = loop {
        if let Some(at) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
            break at;
        }
        let n = stream.read(&mut chunk).ok()?;
        if n == 0 {
            return None;
        }
        bytes.extend_from_slice(&chunk[..n]);
    };
    let head = String::from_utf8_lossy(&bytes[..split]).into_owned();
    let mut body = bytes[split + 4..].to_vec();
    let mut lines = head.lines();
    let target = lines.next()?.split(' ').nth(1)?.to_owned();
    let headers: Vec<(String, String)> = lines
        .filter_map(|line| line.split_once(':'))
        .map(|(name, value)| (name.trim().to_ascii_lowercase(), value.trim().to_owned()))
        .collect();
    let header = |name: &str| {
        headers
            .iter()
            .find(|(n, _)| n == name)
            .map(|(_, v)| v.clone())
    };
    let length: usize = header("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    while body.len() < length {
        let n = stream.read(&mut chunk).ok()?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&chunk[..n]);
    }
    Some(Seen {
        target,
        authorization: header("authorization"),
        body,
    })
}

/// A CA made at run time, and a certificate it signs for 127.0.0.1.
struct Pki {
    ca_pem: String,
    cert_pem: String,
    key_pem: String,
}

impl Pki {
    fn new() -> Result<Pki, String> {
        let fail = |what: &str, e: rcgen::Error| format!("{what}: {e}");
        let mut ca_params = rcgen::CertificateParams::new(Vec::<String>::new())
            .map_err(|e| fail("the CA's parameters", e))?;
        ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
        let ca_key = rcgen::KeyPair::generate().map_err(|e| fail("the CA's key", e))?;
        let ca = rcgen::CertifiedIssuer::self_signed(ca_params, ca_key)
            .map_err(|e| fail("the CA", e))?;
        let key = rcgen::KeyPair::generate().map_err(|e| fail("the server's key", e))?;
        let cert = rcgen::CertificateParams::new(vec!["127.0.0.1".to_owned()])
            .map_err(|e| fail("the server's parameters", e))?
            .signed_by(&key, &*ca)
            .map_err(|e| fail("the server's certificate", e))?;
        Ok(Pki {
            ca_pem: ca.pem(),
            cert_pem: cert.pem(),
            key_pem: key.serialize_pem(),
        })
    }

    /// The TLS configuration of the gateway: its certificate, and no client certificate asked.
    fn server_config(&self) -> Result<Arc<rustls::ServerConfig>, String> {
        let chain = vec![
            CertificateDer::from_pem_slice(self.cert_pem.as_bytes())
                .map_err(|e| format!("the server's certificate: {e}"))?,
        ];
        let key = PrivateKeyDer::from_pem_slice(self.key_pem.as_bytes())
            .map_err(|e| format!("the server's key: {e}"))?;
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("the protocol versions: {e}"))?
        .with_no_client_auth()
        .with_single_cert(chain, key)
        .map_err(|e| format!("the server's configuration: {e}"))?;
        Ok(Arc::new(config))
    }
}
