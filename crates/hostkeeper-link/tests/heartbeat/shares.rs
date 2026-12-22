//! How a call's time bound is shared among the addresses it dials: the JSON link gives each
//! address its own equal share for its connect and handshake, as the gRPC link does, and the
//! address that answers has the rest of the bound ([`Transport::connect_staged`], which
//! [`TcpTransport`] keeps on a loopback socket with a port the system chose); and the reach's own
//! dial ([`Reach::handshake`]), which enrollment shares with the gRPC link.

use std::io::{self, ErrorKind, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use hostkeeper_config::daemon::DaemonConfig;
use hostkeeper_link::testing::{FakeClock, FakeLookup, RecordingLog};
use hostkeeper_link::{
    CALL_SECS, Conn, CoordinatorLink, Handshook, JsonMtlsLink, LinkError, Reach, TcpTransport,
    Transport,
};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{ClientConfig, RootCertStore, ServerConfig};
use tokio_rustls::TlsAcceptor;

use crate::grpc::DuplexDial;
use crate::link::beat;
use crate::tls::{
    COORDINATOR, COORDINATOR_IP, Close, Farm, Leaf, PipeTransport, Pki, config_text, http, serve,
};

/// The address the name looks up to in the tests of a black hole: it takes a connection and
/// never answers.
const HOLE_IP: IpAddr = IpAddr::V4(Ipv4Addr::new(192, 0, 2, 3));

/// A transport whose connection to [`HOLE_IP`] holds for all of the share it is given and then
/// times out, as a black-holed address does, on `clock`; any other address is `pipe`'s. A
/// connection with no time left times out at once. It keeps the host, the share and the bound
/// of each connection, in order.
struct Staging {
    pipe: Arc<PipeTransport>,
    clock: Arc<FakeClock>,
    staged: Mutex<Vec<(String, u64, u64)>>,
}

impl Staging {
    fn staged(&self) -> Vec<(String, u64, u64)> {
        self.staged.lock().expect("the connections").clone()
    }
}

impl Transport for Staging {
    fn connect(&self, host: &str, port: u16) -> io::Result<Box<dyn Conn>> {
        self.pipe.connect(host, port)
    }

    /// A connection made with one bound for all of it holds a black hole for all of it.
    fn connect_within(&self, host: &str, port: u16, secs: u64) -> io::Result<Box<dyn Conn>> {
        self.connect_staged(host, port, secs, secs, &Handshook::default())
    }

    fn connect_staged(
        &self,
        host: &str,
        port: u16,
        share: u64,
        secs: u64,
        _handshook: &Handshook,
    ) -> io::Result<Box<dyn Conn>> {
        self.staged
            .lock()
            .expect("the connections")
            .push((host.to_owned(), share, secs));
        if secs == 0 {
            return Err(ErrorKind::TimedOut.into());
        }
        if host == HOLE_IP.to_string() {
            self.clock.advance(share);
            return Err(ErrorKind::TimedOut.into());
        }
        self.connect(host, port)
    }
}

/// Catches a JSON link that gives each address the time left of the whole call (a black-holed
/// first address then holds all of [`CALL_SECS`] and no address after it is dialed in time): the
/// name looks up to [`HOLE_IP`] and `coordinator_ip` is the coordinator; the hole is given half
/// of the bound, the coordinator the other half for its handshake and the rest of the call, and
/// the heartbeat reaches it.
#[test]
fn a_json_heartbeat_whose_first_address_black_holes_reaches_the_next_within_the_bound() {
    let farm = Farm::new();
    let pki = Pki::with_bundle("shares-json", &farm.ca.pem);
    let text = config_text(
        &format!("https://{COORDINATOR}:8443"),
        &farm.ca.sha256_hex(),
    );
    let config = DaemonConfig::parse(&format!("coordinator_ip = \"{COORDINATOR_IP}\"\n{text}"))
        .expect("a daemon config");
    let lookup = Arc::new(FakeLookup::answering(&[HOLE_IP]));
    let reach = Reach::new(&config, lookup, Arc::new(RecordingLog::default())).expect("a reach");
    let clock = Arc::new(FakeClock::new(0, 0));
    let pipe = Arc::new(PipeTransport::default());
    let transport = Arc::new(Staging {
        pipe: Arc::clone(&pipe),
        clock: Arc::clone(&clock),
        staged: Mutex::new(Vec::new()),
    });
    let link = JsonMtlsLink::new(
        &config,
        &pki.root(),
        Arc::new(reach),
        transport.clone(),
        clock,
        Arc::new(RecordingLog::default()),
    );
    let server = serve(&pipe, farm.server(), Close::Notify, |_| {
        http(200, r#"{"reply":"nothing"}"#)
    });
    let reply = link.heartbeat(&farm.host.identity(), &beat());
    assert!(reply.is_ok(), "{reply:?}");
    assert!(server.join().expect("the server").is_some());
    assert_eq!(CALL_SECS, 10);
    assert_eq!(
        transport.staged(),
        [
            (HOLE_IP.to_string(), 5, 10),
            (COORDINATOR_IP.to_string(), 5, 5),
        ]
    );
}

/// Catches a staged connection that keeps the share past its handshake, or that lets the
/// handshake run past its share: before [`Handshook::set`] a write is refused once the share has
/// passed on the transport's clock; after it, writes go on until the whole bound has passed.
#[test]
fn a_staged_connection_holds_its_share_until_the_handshake_and_its_bound_after() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).expect("a loopback listener");
    let port = listener.local_addr().expect("its address").port();
    let server = std::thread::spawn(move || {
        let held: Vec<_> = (0..2)
            .map(|_| listener.accept().expect("a connection").0)
            .collect();
        held
    });
    let clock = Arc::new(FakeClock::new(0, 500));
    let transport = TcpTransport::new(clock.clone());

    let unshaken = Handshook::default();
    let mut slow = transport
        .connect_staged("127.0.0.1", port, 2, 10, &unshaken)
        .expect("connected");
    slow.write_all(b"x").expect("inside the share");
    clock.advance(2);
    assert_eq!(
        slow.write(b"x").expect_err("past the share").kind(),
        ErrorKind::TimedOut
    );

    let handshook = Handshook::default();
    let mut shaken = transport
        .connect_staged("127.0.0.1", port, 2, 10, &handshook)
        .expect("connected");
    assert!(!handshook.is_set());
    handshook.set();
    assert!(handshook.is_set());
    clock.advance(9);
    shaken
        .write_all(b"x")
        .expect("past the share, inside the bound");
    clock.advance(1);
    assert_eq!(
        shaken.write(b"x").expect_err("past the bound").kind(),
        ErrorKind::TimedOut
    );
    drop(server.join().expect("the server"));
}

/// The client configuration of a dial that trusts `farm`'s CA and presents no certificate.
fn client_config(farm: &Farm) -> Arc<ClientConfig> {
    let mut roots = RootCertStore::empty();
    roots
        .add(CertificateDer::from(farm.ca.der.clone()))
        .expect("the CA");
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("versions")
        .with_root_certificates(roots)
        .with_no_client_auth();
    Arc::new(config)
}

/// A server configuration presenting `leaf`, asking for no client certificate.
fn server_without_clients(leaf: &Leaf) -> Arc<ServerConfig> {
    let chain: Vec<CertificateDer<'static>> =
        CertificateDer::pem_slice_iter(leaf.cert_pem.as_bytes())
            .collect::<Result<_, _>>()
            .expect("the server chain");
    let key = PrivateKeyDer::from_pem_slice(leaf.key_pem.as_bytes()).expect("the server key");
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let config = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("versions")
        .with_no_client_auth()
        .with_single_cert(chain, key)
        .expect("a server configuration");
    Arc::new(config)
}

/// The daemon config of the coordinator of `farm` at `https://coordinator.test:8443`.
fn farm_config(farm: &Farm) -> DaemonConfig {
    let text = config_text(
        &format!("https://{COORDINATOR}:8443"),
        &farm.ca.sha256_hex(),
    );
    DaemonConfig::parse(&text).expect("a daemon config")
}

/// Catches a reach whose own dial does not prove the name or does not remember what it reached
/// (as the gRPC link's does): over an address the name looks up to, the handshake with a
/// certificate for the name completes and that address is remembered; with nothing to dial, it
/// fails with the lookup's error and dials nothing.
#[test]
fn the_reachs_own_dial_proves_the_name_and_remembers_the_address() {
    let farm = Farm::new();
    let config = farm_config(&farm);
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .expect("a runtime");

    let lookup = Arc::new(FakeLookup::answering(&[COORDINATOR_IP]));
    let reach = Reach::new(&config, lookup, Arc::new(RecordingLog::default())).expect("a reach");
    let dial = DuplexDial::default();
    let (client, server) = tokio::io::duplex(1 << 16);
    dial.queue(client);
    let acceptor = TlsAcceptor::from(server_without_clients(&farm.coordinator));
    let accepted = runtime.spawn(async move { acceptor.accept(server).await.map(drop) });
    let reached =
        runtime.block_on(reach.handshake(&dial, &client_config(&farm), Duration::from_secs(5)));
    assert!(reached.is_ok(), "{:?}", reached.err());
    runtime
        .block_on(accepted)
        .expect("the server")
        .expect("its handshake");
    assert_eq!(dial.dialed(), [(COORDINATOR_IP.to_string(), 8443)]);
    assert_eq!(
        reach.remembered(),
        Some(SocketAddr::new(COORDINATOR_IP, 8443))
    );

    let failing = Arc::new(FakeLookup::failing(ErrorKind::NotFound));
    let nowhere = Reach::new(&config, failing, Arc::new(RecordingLog::default())).expect("a reach");
    let none = DuplexDial::default();
    let refused =
        runtime.block_on(nowhere.handshake(&none, &client_config(&farm), Duration::from_secs(5)));
    assert_eq!(
        refused.err(),
        Some(LinkError::Transport(ErrorKind::NotFound))
    );
    assert_eq!(none.dialed(), Vec::<(String, u16)>::new());
}
