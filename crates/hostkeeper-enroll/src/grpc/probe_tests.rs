//! The probe of `GrpcEnroll` (`probe.rs`): which chains it takes and returns, against loopback
//! servers with TLS and the tests' dial ([`Direct`]) of `tests.rs`.

use std::net::TcpListener;
use std::sync::Arc;

use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::{ServerConfig, ServerConnection};

use super::GrpcEnroll;
use super::server::{Double, Loopback, pki};
use super::tests::{Direct, TIMEOUT, bare_request, client_of, error_of, nowhere, pin_of};
use crate::key::{HostKey, OsEntropy};
use crate::wire::{CoordinatorEnroll, EnrollRequest};

/// Catches the chain's last certificate not being what `presented_ca_der` returns: a coordinator
/// that presents its certificate and then the CA gives the CA, and one that presents its
/// certificate alone gives that certificate (whose hash is not the CA's), which is not trusted.
#[test]
fn presented_ca_der_is_the_last_certificate_of_the_chain() {
    let pki = pki();
    for (chain, last, trusted) in [
        (&pki.chain_pem, &pki.ca_der, true),
        (&pki.leaf_pem, &pki.leaf_der, false),
    ] {
        let server = Loopback::start(chain, &pki.server_key_pem, None, Double::default());
        let mut grpc = client_of(server.port, &pki.ca_der, nowhere());
        assert_eq!(grpc.presented_ca_der().expect("a chain"), *last);
        assert_eq!(grpc.trusted.is_some(), trusted);
    }
}

/// Catches a peer that takes the connection and ends it without a TLS handshake being taken for
/// a coordinator: the probe fails, naming the coordinator.
#[test]
fn a_peer_that_does_not_speak_tls_fails_the_probe() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a listener");
    let port = listener.local_addr().expect("its address").port();
    let peer = std::thread::spawn(move || drop(listener.accept()));
    let mut grpc = client_of(port, &pki().ca_der, nowhere());
    let said = error_of(grpc.presented_ca_der());
    peer.join().expect("the peer ended");
    assert!(
        said.starts_with(&format!("cannot read the CA of 127.0.0.1:{port}: ")),
        "{said}"
    );
}

/// Catches a coordinator that speaks only TLS 1.2 not being read: its handshake signature is
/// verified by the probe as a TLS 1.3 one is, and the chain it presented gives its CA.
#[test]
fn a_coordinator_that_speaks_only_tls_1_2_is_read() {
    let pki = pki();
    let chain = vec![
        CertificateDer::from(pki.leaf_der.clone()),
        CertificateDer::from(pki.ca_der.clone()),
    ];
    let key = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(pki.server_key_der.clone()));
    let config =
        ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_protocol_versions(&[&rustls::version::TLS12])
            .expect("TLS 1.2")
            .with_no_client_auth()
            .with_single_cert(chain, key)
            .expect("a certificate and its key");
    let listener = TcpListener::bind("127.0.0.1:0").expect("a listener");
    let port = listener.local_addr().expect("its address").port();
    let config = Arc::new(config);
    let peer = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("a connection");
        let mut connection = ServerConnection::new(config).expect("a TLS connection");
        connection
            .complete_io(&mut stream)
            .expect("the handshake ends");
    });
    let mut grpc = client_of(port, &pki.ca_der, nowhere());
    assert_eq!(grpc.presented_ca_der().expect("a chain"), pki.ca_der);
    peer.join().expect("the peer ended");
}

/// Catches a probe that takes a chain it should refuse, or stops at the first address that
/// presents one: a server whose chain ends in another CA and one whose chain is of the pinned CA
/// but for another name are passed, and the coordinator after them gives the pinned CA, which is
/// trusted; the call after it passes the same two and reaches the coordinator alone. When no
/// address presents the pinned CA for the name, the CA of another that one presented is returned
/// and not trusted, and the call after it sends nothing; when none presented another CA either,
/// the probe fails with why the last address was refused.
#[test]
fn the_probe_and_the_calls_go_past_a_chain_of_another_ca_or_another_name() {
    let other = pki();
    let pki = pki();
    let doubles = [0, 1, 2].map(|_| Double::default());
    let servers = [
        (&other.chain_pem, &other.server_key_pem),
        (&pki.elsewhere_chain_pem, &pki.elsewhere_key_pem),
        (&pki.chain_pem, &pki.server_key_pem),
    ];
    let servers: Vec<Loopback> = servers
        .iter()
        .zip(&doubles)
        .map(|((chain, key), double)| Loopback::start(chain, key, None, double.clone()))
        .collect();
    let ports: Vec<u16> = servers.iter().map(|server| server.port).collect();
    let through = |ports: &[u16]| {
        GrpcEnroll::new(
            "https://coordinator.example:8443",
            Arc::new(Direct(ports.to_vec())),
            pin_of(&pki.ca_der),
            nowhere(),
            TIMEOUT,
        )
        .expect("a client")
    };

    let mut grpc = through(&ports);
    assert_eq!(grpc.presented_ca_der().expect("the CA"), pki.ca_der);
    assert!(grpc.trusted.is_some());
    let key = HostKey::generate(&mut OsEntropy).expect("a key");
    let request = EnrollRequest {
        csr_der: key.csr_der().expect("a CSR"),
        ..bare_request()
    };
    grpc.enroll(&request).expect("an Enroll");
    let calls: Vec<usize> = doubles.iter().map(|d| d.calls().len()).collect();
    assert_eq!(calls, [0, 0, 1]);

    let mut grpc = through(&ports[..2]);
    assert_eq!(grpc.presented_ca_der().expect("a CA"), other.ca_der);
    assert!(grpc.trusted.is_none());
    assert_eq!(
        error_of(grpc.enroll(&bare_request())),
        "the coordinator's CA has not been read: presented_ca_der comes first"
    );

    let mut grpc = through(&ports[1..2]);
    let said = error_of(grpc.presented_ca_der());
    assert!(
        said.starts_with(
            "cannot read the CA of coordinator.example:8443: invalid peer certificate: "
        ),
        "{said}"
    );
    assert!(grpc.trusted.is_none());
    let calls: Vec<usize> = doubles.iter().map(|d| d.calls().len()).collect();
    assert_eq!(calls, [0, 0, 1]);
}

/// Catches a probe that trusts a chain whose last certificate has the pinned SHA-256 but is no
/// certificate it can verify a chain with: the handshake is refused, nothing is trusted, and the
/// probe fails saying so.
#[test]
fn a_pinned_ca_that_is_no_usable_certificate_is_refused() {
    let pki = pki();
    let garbage = b"not a certificate".to_vec();
    let chain = vec![
        CertificateDer::from(pki.leaf_der.clone()),
        CertificateDer::from(garbage.clone()),
    ];
    let key = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(pki.server_key_der.clone()));
    let config =
        ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .expect("versions")
            .with_no_client_auth()
            .with_single_cert(chain, key)
            .expect("a certificate and its key");
    let listener = TcpListener::bind("127.0.0.1:0").expect("a listener");
    let port = listener.local_addr().expect("its address").port();
    let config = Arc::new(config);
    let peer = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("a connection");
        let mut connection = ServerConnection::new(config).expect("a TLS connection");
        // The client refuses the chain: the handshake ends in its alert.
        drop(connection.complete_io(&mut stream));
    });
    let mut grpc = client_of(port, &garbage, nowhere());
    let said = error_of(grpc.presented_ca_der());
    peer.join().expect("the peer ended");
    assert_eq!(
        said,
        format!("cannot read the CA of 127.0.0.1:{port}: invalid peer certificate: BadEncoding")
    );
    assert!(grpc.trusted.is_none());
}
