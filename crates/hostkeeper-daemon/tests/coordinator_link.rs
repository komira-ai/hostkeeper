//! The shipped daemon's heartbeat link (`hostkeeper_daemon::links::HostLink`, which
//! `cli::host_links` gives the heartbeat loop) against the real coordinator: its heartbeat
//! listener (`hostkeeper_coordinator::listen::serve`) on a loopback socket of port 0, behind the
//! TLS of a test CA, asking for a client certificate of that CA. The daemon's pki directory holds
//! a host certificate of the same CA, and its config names the listener's address and pins the
//! CA's SHA-256, as enrollment and the operator leave them on a host.

mod support;
mod support_apt;

use std::fs;
use std::net::{IpAddr, SocketAddr};
use std::num::NonZeroU64;
use std::path::Path;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use hostkeeper_config::daemon::DaemonConfig;
use hostkeeper_coordinator::http::{Surface, handle};
use hostkeeper_coordinator::listen::{Listener, MAX_CONNECTIONS, serve};
use hostkeeper_coordinator::service::Coordinator;
use hostkeeper_daemon::Daemon;
use hostkeeper_daemon::cli::host_links;
use hostkeeper_daemon::coordinator_address::ADDRESS_FILE;
use hostkeeper_daemon::keep_dhcp::{
    DROP_IN, DROP_IN_NAME, KeepDhcp, KeepDhcpPaths, RouteError, RouteLookup,
};
use hostkeeper_daemon::links::{HostLink, coordinator_link};
use hostkeeper_launchd::PlatformKind;
use hostkeeper_link::testing::RecordingLog;
use hostkeeper_link::{
    ANNOUNCED, BeatOutcome, ClientIdentity, CoordinatorLink, Dispatch, Feature, Heartbeat, Job,
    LinkError, Platform, Reach, Renewal, SystemLookup, TrustFault,
};
use hostkeeper_proto::hostkeeper::release::v1::Target;
use hostkeeper_testkit::Scratch;
use hostkeeper_tls::TlsSource;
use http_body_util::{BodyExt, Full};
use serde_json::Value;
use support::coordinated::coordinator_over;
use support::pki::{Ca, HOST, Leaf, config, enroll, files_under, scratch};
use support::typed::set_release;
use support::{OWN, Rig, alerting, lines};
use support_apt::{AptRig, services};

/// The operator token of the coordinator, for its status.
const OPERATOR: &str = support::coordinated::OPERATOR;

/// How long the coordinator waits for a client, as its own default.
const PATIENCE: Duration = Duration::from_secs(10);

/// The heartbeat period the tests give `host_links`; nothing waits for it.
const PERIOD: NonZeroU64 = NonZeroU64::new(60).expect("not zero");

/// A coordinator that runs `web` on the role `daemon`, over the files of `dir`, ordering at
/// once (no quiet period). Nothing is desired until CI sets a version ([`Listening::set_web`]).
fn coordinator(dir: &Path) -> Arc<Coordinator> {
    coordinator_over(dir, "web", "")
}

/// The coordinator's heartbeat listener on a loopback socket of port 0, served on a runtime of
/// the test's own for as long as it lives; `accepted` holds, for each connection it took, the
/// protocols its client offered ([`offered`]).
struct Listening {
    coordinator: Arc<Coordinator>,
    addr: SocketAddr,
    accepted: Arc<Mutex<Vec<Vec<String>>>>,
    runtime: tokio::runtime::Runtime,
    _dir: Scratch,
}

impl Listening {
    /// The coordinator of [`coordinator`], serving with a certificate of `ca` and asking for a
    /// client certificate of `ca`.
    fn new(name: &str, ca: &Ca) -> Listening {
        let dir = scratch(name);
        let coordinator = coordinator(dir.path());
        let leaf = ca.coordinator();
        let tls = TlsSource::fixed(
            "heartbeat",
            leaf.cert_pem.as_bytes(),
            leaf.key_pem.as_bytes(),
            Some(ca.pem.as_bytes()),
        )
        .expect("the listener's TLS");
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("a runtime");
        let tcp = runtime
            .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
            .expect("a loopback socket");
        let addr = tcp.local_addr().expect("its address");
        let accepted = Arc::new(Mutex::new(Vec::new()));
        let counted = Arc::clone(&accepted);
        let tcp = Arc::new(tcp);
        let accept = move || {
            let tcp = Arc::clone(&tcp);
            let counted = Arc::clone(&counted);
            async move {
                let (stream, _) = tcp.accept().await?;
                let protocols = offered(&stream).await?;
                counted.lock().expect("the connections").push(protocols);
                Ok::<_, std::io::Error>(stream)
            }
        };
        let listener = Listener {
            accept,
            tls,
            surface: Surface::Heartbeat,
        };
        runtime.spawn(serve(
            listener,
            Arc::clone(&coordinator),
            PATIENCE,
            MAX_CONNECTIONS,
        ));
        Listening {
            coordinator,
            addr,
            accepted,
            runtime,
            _dir: dir,
        }
    }

    /// CI sets `web` to 2.0 with the release that lists `entry` for every platform.
    fn set_web(&self, entry: &Target) {
        set_release(&self.coordinator, "web", "2.0", entry);
    }

    /// The connections the listener took so far: for each, the protocols its client offered.
    fn accepted(&self) -> Vec<Vec<String>> {
        self.accepted.lock().expect("the connections").clone()
    }

    /// The hosts the coordinator's status lists under `web`, as JSON.
    fn hosts_of_web(&self) -> Vec<Value> {
        let request = hyper::Request::builder()
            .method("GET")
            .uri("/v1/status")
            .header("authorization", format!("Bearer {OPERATOR}"))
            .body(Full::new(Bytes::new()))
            .expect("a request");
        let body = self.runtime.block_on(async {
            let response = handle(
                &self.coordinator,
                Surface::Control,
                &None,
                request,
                PATIENCE,
            )
            .await;
            assert_eq!(response.status().as_u16(), 200);
            response
                .into_body()
                .collect()
                .await
                .expect("a body")
                .to_bytes()
        });
        let status: Value = serde_json::from_slice(&body).expect("JSON");
        status["per_service"]["web"]["hosts"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    /// The daemon config of a host of this coordinator: its address, and `pinned`'s SHA-256.
    fn config(&self, pinned: &Ca) -> DaemonConfig {
        config(
            &format!("https://127.0.0.1:{}", self.addr.port()),
            &pinned.sha256_hex(),
        )
    }
}

/// The application protocols (ALPN) the client of `stream` offers in its TLS ClientHello, read
/// without taking the bytes off the stream, so the coordinator's handshake still reads them:
/// `["http/1.1"]` from the JSON link, `["h2"]` from the gRPC link. The hello is parsed by its
/// structure, so no byte of its random or key shares is mistaken for the extension.
async fn offered(stream: &tokio::net::TcpStream) -> std::io::Result<Vec<String>> {
    let mut buf = vec![0_u8; 16 * 1024];
    let hello = loop {
        stream.readable().await?;
        let n = stream.peek(&mut buf).await?;
        let whole = (n >= 5).then(|| 5 + usize::from(u16::from_be_bytes([buf[3], buf[4]])));
        match whole {
            Some(len) if n >= len => break &buf[..len],
            _ if n == 0 => return Ok(Vec::new()),
            _ => tokio::task::yield_now().await,
        }
    };
    Ok(alpn_of(hello).unwrap_or_default())
}

/// The ALPN protocol names of a TLS record holding a ClientHello, or `None` when it is not one
/// or has no ALPN extension.
fn alpn_of(record: &[u8]) -> Option<Vec<String>> {
    let take = |at: &mut usize, n: usize| -> Option<&[u8]> {
        let bytes = record.get(*at..*at + n)?;
        *at += n;
        Some(bytes)
    };
    let len16 = |bytes: &[u8]| usize::from(u16::from_be_bytes([bytes[0], bytes[1]]));
    // Record header (5), handshake header (4), legacy version (2), random (32).
    let mut at = 5 + 4 + 2 + 32;
    let session = usize::from(take(&mut at, 1)?[0]);
    take(&mut at, session)?;
    let suites = len16(take(&mut at, 2)?);
    take(&mut at, suites)?;
    let compression = usize::from(take(&mut at, 1)?[0]);
    take(&mut at, compression)?;
    let extensions = len16(take(&mut at, 2)?);
    let end = at + extensions;
    while at < end {
        let kind = len16(take(&mut at, 2)?);
        let len = len16(take(&mut at, 2)?);
        let data = take(&mut at, len)?;
        if kind == 0x0010 {
            let mut names = Vec::new();
            let mut i = 2;
            while i < data.len() {
                let n = usize::from(data[i]);
                names.push(String::from_utf8_lossy(data.get(i + 1..i + 1 + n)?).into_owned());
                i += 1 + n;
            }
            return Some(names);
        }
    }
    None
}

/// The protocols one connection of each link offers.
fn json() -> Vec<String> {
    vec!["http/1.1".to_owned()]
}

fn grpc() -> Vec<String> {
    vec!["h2".to_owned()]
}

/// A dispatcher that keeps each job for the test, which never runs it: the order a reply
/// carries is seen to reach the daemon, and nothing of it runs.
struct Kept(Mutex<Sender<Job>>);

impl Dispatch for Kept {
    fn start(&self, job: Job) {
        let sent = self.0.lock().expect("the sender").send(job);
        assert!(sent.is_ok(), "the test keeps every job");
    }
}

fn kept() -> (Arc<Kept>, Receiver<Job>) {
    let (sender, jobs) = mpsc::channel();
    (Arc::new(Kept(Mutex::new(sender))), jobs)
}

/// A heartbeat that names no service, as the loop sends one.
fn bare_beat() -> Heartbeat {
    Heartbeat {
        platform: Platform::LinuxX86_64,
        agent_version: hostkeeper_config::names::Version::from(OWN),
        features: ANNOUNCED.to_vec(),
        services: Vec::new(),
        sent_unix: 0,
        renewal: Renewal::default(),
        trusted_root: None,
        installers: Vec::new(),
        repositories: None,
        facts_generation: None,
        remote_login_probe: None,
        full_disk_access: None,
        operator_keys: None,
        ssh: None,
        prerequisites: None,
        maintenance: None,
        bmc: None,
        serial_console: None,
        health: None,
    }
}

fn identity_of(leaf: &Leaf) -> ClientIdentity {
    ClientIdentity::new(
        leaf.cert_pem.as_bytes().to_vec(),
        leaf.key_pem.as_bytes().to_vec(),
    )
}

/// Catches a shipped daemon whose heartbeat never reaches its coordinator: the heartbeat loop of
/// `host_links`, on a host enrolled with a certificate of the pinned CA and running `web`, sends
/// its heartbeat to the coordinator the config names; the coordinator then lists the host
/// under `web` by the node id of its certificate, at the version the daemon has installed, with
/// the daemon's platform and its own version as the agent's; and the coordinator's update of
/// `web` to 2.0, which it sends only to a daemon that announced `order-v1`, comes back to the
/// daemon as an order. The first heartbeat goes over JSON (its connection offers `http/1.1`);
/// the reply advertised gRPC, so the next goes over gRPC (its connection offers `h2`) and is
/// answered there: a gRPC call that failed would have been sent again over JSON on a third
/// connection.
#[test]
fn the_shipped_heartbeat_reaches_the_coordinator_and_its_order_reaches_the_daemon() {
    let ca = Ca::new("hostkeeper test ca");
    let listening = Listening::new("shipped-link-coordinator", &ca);
    let apt = AptRig::new("shipped-link-daemon");
    services::based(&apt, "web");
    listening.set_web(&services::publish(&apt, "web", "2.0"));
    let daemon = Arc::new(Daemon::new(
        listening.config(&ca),
        apt.rig.dirs(),
        apt.ports(),
        OWN,
    ));
    let files = files_under(apt.rig.scratch.path());
    enroll(&files.pki, &ca.host(), &ca);
    let (dispatch, jobs) = kept();
    // No maintenance look: the coordinator advertises `maintenance-v1`, and the shipped source
    // would run the runner's own package manager.
    let links = hostkeeper_daemon::links::Links {
        dispatch,
        maintenance: None,
        ..host_links(
            &daemon,
            &files,
            PERIOD,
            PlatformKind::Linux,
            hostkeeper_daemon::maintenance_collect::LinuxScope::default(),
            Box::new(hostkeeper_daemon::NoWatchdog),
        )
    };
    assert!(
        links.operator_keys.is_some(),
        "the shipped links keep operator keys, so the daemon announces operator-keys-v1"
    );
    let mut heartbeater = links.heartbeater(&daemon);

    assert_eq!(heartbeater.beat_once(), BeatOutcome::Sent);
    assert_eq!(
        listening.accepted(),
        [json()],
        "the first heartbeat goes over JSON"
    );
    let hosts = listening.hosts_of_web();
    assert_eq!(hosts.len(), 1, "{hosts:?}");
    let host = &hosts[0];
    assert_eq!(host["node_id"], HOST);
    assert_eq!(host["version"], support::BASE);
    // The daemon announces the platform it was built for (`links::PLATFORM`).
    let platform = if cfg!(target_os = "macos") {
        "darwin-arm64"
    } else if cfg!(target_arch = "aarch64") {
        "linux-arm64"
    } else {
        "linux-x86_64"
    };
    assert_eq!(host["platform"], platform);
    assert_eq!(host["agent"]["name"], "hostkeeper");
    assert_eq!(host["agent"]["version"], OWN.to_string());
    assert_eq!(
        host["holds_slot"], false,
        "the JSON route carries no order: it holds no slot"
    );
    assert!(jobs.try_recv().is_err(), "the JSON reply orders nothing");

    assert_eq!(heartbeater.beat_once(), BeatOutcome::Sent);
    assert_eq!(
        listening.accepted(),
        [json(), grpc()],
        "the next one over gRPC, answered there"
    );
    let hosts = listening.hosts_of_web();
    assert_eq!(hosts.len(), 1, "still the one host");
    assert_eq!(
        hosts[0]["holds_slot"], true,
        "the update of web is ordered, from the release's apt entry, to a daemon that announced apt"
    );
    assert!(
        jobs.try_recv().is_ok(),
        "the coordinator's order, which it sends with its terms only to a daemon that \
         announced order-v1, is handed to the executor"
    );
}

/// Catches a link of the shipped daemon that answers without asking the coordinator (as the
/// link of a build without one did, `Transport(Unsupported)`), or that speaks gRPC before the
/// coordinator advertised it: the link of `host_links` answers the reply of the coordinator,
/// whose features are those it serves of the ones the heartbeat announced, `grpc-v1` among
/// them; and
/// `coordinator_link` starts on the JSON route and goes over to gRPC once that reply came.
#[test]
fn the_link_of_host_links_answers_the_coordinators_reply() {
    let ca = Ca::new("hostkeeper test ca");
    let listening = Listening::new("host-links-reply-coordinator", &ca);
    let rig = Rig::new("host-links-reply-daemon");
    let daemon = Arc::new(Daemon::new(
        listening.config(&ca),
        rig.dirs(),
        rig.ports(),
        OWN,
    ));
    let files = files_under(rig.scratch.path());
    enroll(&files.pki, &ca.host(), &ca);
    let links = host_links(
        &daemon,
        &files,
        PERIOD,
        PlatformKind::Linux,
        hostkeeper_daemon::maintenance_collect::LinuxScope::default(),
        Box::new(hostkeeper_daemon::NoWatchdog),
    );

    let reply = links
        .link
        .heartbeat(&identity_of(&ca.host()), &bare_beat())
        .expect("the coordinator's reply");
    assert_eq!(
        reply.features,
        [
            Feature::DeferredV1,
            Feature::HaltV1,
            Feature::HeartbeatV2,
            Feature::ForcedV1,
            Feature::OrderV1,
            Feature::VerdictAcksV1,
            Feature::GrpcV1,
            Feature::TargetV1
        ],
        "the announced features the coordinator echoes: all but install-v1 and abort-v1"
    );

    let log = Arc::new(RecordingLog::default());
    let config = listening.config(&ca);
    let reach = Reach::new(&config, Arc::new(SystemLookup), log.clone()).expect("a reach");
    let negotiated = coordinator_link(
        &config,
        &files.pki,
        &Arc::new(reach),
        rig.clock.clone(),
        log.clone(),
    )
    .expect("a link");
    assert!(
        !negotiated.uses_grpc(),
        "nothing is known of the coordinator"
    );
    let identity = identity_of(&ca.host());
    assert!(negotiated.heartbeat(&identity, &bare_beat()).is_ok());
    assert!(negotiated.uses_grpc(), "the reply advertised grpc-v1");
    assert!(negotiated.heartbeat(&identity, &bare_beat()).is_ok());
    assert_eq!(
        listening.accepted(),
        [json(), json(), grpc()],
        "the link of host_links, then this one over JSON, then over gRPC"
    );
    assert_eq!(log.lines(), Vec::<String>::new());
}

/// Catches a link that trusts a coordinator its config does not pin: with the config pinning
/// another CA than the one the pki directory's bundle and the coordinator's certificate are
/// of, the heartbeat is not sent, as untrusted, and the coordinator lists no host.
#[test]
fn a_coordinator_whose_ca_is_not_the_pinned_one_hears_no_heartbeat() {
    let ca = Ca::new("hostkeeper test ca");
    let other = Ca::new("another ca");
    let listening = Listening::new("unpinned-coordinator", &ca);
    let rig = Rig::new("unpinned-daemon");
    rig.add("web", "1.0");
    let daemon = Arc::new(Daemon::new(
        listening.config(&other),
        rig.dirs(),
        rig.ports(),
        OWN,
    ));
    let files = files_under(rig.scratch.path());
    enroll(&files.pki, &ca.host(), &ca);
    let links = host_links(
        &daemon,
        &files,
        PERIOD,
        PlatformKind::Linux,
        hostkeeper_daemon::maintenance_collect::LinuxScope::default(),
        Box::new(hostkeeper_daemon::NoWatchdog),
    );

    assert_eq!(
        links.link.heartbeat(&identity_of(&ca.host()), &bare_beat()),
        Err(LinkError::Untrusted(TrustFault::NoPinnedCa))
    );
    assert_eq!(
        listening.accepted(),
        Vec::<Vec<String>>::new(),
        "nothing is dialed"
    );
    assert_eq!(listening.hosts_of_web(), Vec::<Value>::new());
}

/// Catches a boot that fails, or a link that dials, on a host that has not enrolled: the
/// heartbeat loop of `host_links` over a pki directory with no generation says what it waits
/// for and sends nothing, and the coordinator takes no connection.
#[test]
fn a_host_not_enrolled_makes_no_link_and_dials_nothing() {
    let ca = Ca::new("hostkeeper test ca");
    let listening = Listening::new("not-enrolled-coordinator", &ca);
    let rig = Rig::new("not-enrolled-daemon");
    // The state directory the daemon's start makes, where the host's links keep its health.
    std::fs::create_dir_all(&rig.state).expect("the state directory");
    let (daemon, alerts) = alerting(Daemon::new(
        listening.config(&ca),
        rig.dirs(),
        rig.ports(),
        OWN,
    ));
    let daemon = Arc::new(daemon);
    let files = files_under(rig.scratch.path());
    let links = host_links(
        &daemon,
        &files,
        PERIOD,
        PlatformKind::Linux,
        hostkeeper_daemon::maintenance_collect::LinuxScope::default(),
        Box::new(hostkeeper_daemon::NoWatchdog),
    );
    let mut heartbeater = links.heartbeater(&daemon);

    assert_eq!(heartbeater.beat_once(), BeatOutcome::NotEnrolled);
    assert_eq!(heartbeater.beat_once(), BeatOutcome::NotEnrolled);
    assert_eq!(listening.accepted(), Vec::<Vec<String>>::new());
    assert_eq!(
        lines(&alerts),
        [format!(
            "hostkeeper daemon: not enrolled: waiting for {}",
            files.pki.join("current").display()
        )]
    );
}

/// Catches a daemon that forgets where it reached its coordinator, so that a restart while the
/// coordinator's name cannot be looked up leaves it silent: the shipped link writes the address
/// its heartbeat reached to the state directory's file, once, and says nothing; a state directory
/// the file cannot be written to leaves the heartbeats sent and is said once for that address.
#[test]
fn the_host_link_keeps_the_address_it_reached_in_the_state_directory() {
    let ca = Ca::new("hostkeeper test ca");
    let listening = Listening::new("kept-address-coordinator", &ca);
    let rig = Rig::new("kept-address-daemon");
    let files = files_under(rig.scratch.path());
    enroll(&files.pki, &ca.host(), &ca);
    let log = Arc::new(RecordingLog::default());
    let link = |state_dir: &Path| {
        HostLink::new(
            listening.config(&ca),
            files.pki.clone(),
            state_dir.to_owned(),
            Arc::new(SystemLookup),
            rig.clock.clone(),
            log.clone(),
        )
    };
    let identity = identity_of(&ca.host());
    let port = listening.addr.port();

    let state_dir = rig.scratch.path().join("kept");
    fs::create_dir(&state_dir).expect("a state directory");
    let kept = link(&state_dir);
    for _ in 0..2 {
        assert!(kept.heartbeat(&identity, &bare_beat()).is_ok());
    }
    assert_eq!(
        fs::read_to_string(state_dir.join(ADDRESS_FILE)).expect("the file"),
        format!(r#"{{"name":"127.0.0.1","address":"127.0.0.1:{port}"}}"#)
    );
    assert_eq!(log.lines(), Vec::<String>::new());

    let missing = rig.scratch.path().join("missing");
    let unkept = link(&missing);
    for _ in 0..2 {
        assert!(unkept.heartbeat(&identity, &bare_beat()).is_ok());
    }
    assert_eq!(
        log.lines(),
        [format!(
            "error: the coordinator's address 127.0.0.1:{port} is not kept in {}: No such file \
             or directory (os error 2)",
            missing.join(ADDRESS_FILE).display()
        )]
    );
}

/// A route lookup that answers `lo` and records the addresses it was asked for.
#[derive(Default)]
struct LoopbackRoute(Mutex<Vec<IpAddr>>);

impl RouteLookup for LoopbackRoute {
    fn interface(&self, addr: IpAddr) -> Result<String, RouteError> {
        self.0.lock().expect("the asked").push(addr);
        Ok("lo".to_owned())
    }
}

/// Catches a keep-DHCP drop-in written for a port the daemon guessed, or never looked at from
/// the heartbeat loop: the shipped link given a keeper has it look the route up to the address its
/// heartbeat reached the coordinator at (the listener's loopback address), and the drop-in goes
/// under netplan's file of the interface the route leaves by, on a scratch root.
#[test]
fn the_host_link_keeps_the_drop_in_for_the_port_its_heartbeat_reached_the_coordinator_by() {
    let ca = Ca::new("hostkeeper test ca");
    let listening = Listening::new("keep-dhcp-coordinator", &ca);
    let rig = Rig::new("keep-dhcp-daemon");
    let files = files_under(rig.scratch.path());
    enroll(&files.pki, &ca.host(), &ca);
    let root = rig.scratch.path().join("root");
    let paths = KeepDhcpPaths::under(&root);
    let network = paths.generated.join(format!("10-netplan-{}.network", "lo"));
    fs::create_dir_all(&paths.generated).expect("netplan's directory");
    fs::write(&network, "[Match]\nName=lo\n").expect("netplan's file of lo");
    let route = Arc::new(LoopbackRoute::default());
    let kept_log = Arc::new(RecordingLog::default());
    let keeper = KeepDhcp::new(
        paths.clone(),
        route.clone(),
        rustix::process::geteuid().as_raw(),
        Arc::new(hostkeeper_link::testing::FakeClock::new(0, 0)),
        kept_log.clone(),
    );
    let link = HostLink::new(
        listening.config(&ca),
        files.pki.clone(),
        rig.state.clone(),
        Arc::new(SystemLookup),
        rig.clock.clone(),
        Arc::new(RecordingLog::default()),
    )
    .keeping_dhcp(Some(Arc::new(keeper)));

    assert!(
        link.heartbeat(&identity_of(&ca.host()), &bare_beat())
            .is_ok()
    );

    let ip: IpAddr = "127.0.0.1".parse().expect("an address");
    assert_eq!(*route.0.lock().expect("the asked"), [ip]);
    let drop_in = paths
        .admin
        .join(format!("10-netplan-{}.network.d", "lo"))
        .join(DROP_IN_NAME);
    assert_eq!(fs::read_to_string(&drop_in).expect("the drop-in"), DROP_IN);
    assert_eq!(
        kept_log.lines(),
        [
            format!("keep_dhcp lo: wrote {}", drop_in.display()),
            format!(
                "keep_dhcp lo: the coordinator is reached by lo; its keep-DHCP drop-in is {}",
                drop_in.display()
            ),
        ]
    );
}

/// Catches a link that cannot be made taken down with the daemon, or logged at every
/// heartbeat: a config whose coordinator address has a path, which the links do not dial,
/// leaves each heartbeat unsent as a transport error, and why is logged once.
#[test]
fn a_link_that_cannot_be_made_leaves_the_heartbeat_unsent_and_says_why_once() {
    let ca = Ca::new("hostkeeper test ca");
    let log = Arc::new(RecordingLog::default());
    let rig = Rig::new("unmade-link");
    let link = HostLink::new(
        config("https://coordinator.example/heartbeat", &ca.sha256_hex()),
        rig.scratch.path().join("pki"),
        rig.scratch.path().to_owned(),
        Arc::new(SystemLookup),
        rig.clock.clone(),
        log.clone(),
    );
    let identity = identity_of(&ca.host());
    for _ in 0..2 {
        assert_eq!(
            link.heartbeat(&identity, &bare_beat()),
            Err(LinkError::Transport(std::io::ErrorKind::Other))
        );
    }
    assert_eq!(
        log.lines(),
        [
            "error: no link to the coordinator: the coordinator address \
             \"https://coordinator.example/heartbeat\" has a path: the heartbeat goes to \
             /v1/heartbeat at its root"
        ]
    );
}
