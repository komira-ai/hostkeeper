//! The daemon's enrollment client ([`EnrollReach`], which `cli::host_enroller` makes its
//! enroller's coordinator from) against the real coordinator: its enrollment, made by its own start
//! from the flags of `serve` with the server certificate it issues for `coordinator.example`,
//! served by its heartbeat listener (`hostkeeper_coordinator::listen::serve`) on a loopback socket
//! of port 0. The daemon config names `https://coordinator.example:<port>` and `coordinator_ip =
//! 127.0.0.1`; what the name looks up to is the test's ([`Names`]), so no name is looked up for
//! real. The client dials as the heartbeat does: the looked-up addresses, then the config's
//! `coordinator_ip`, moving on from one that does not answer or does not prove the name.

mod support;

use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use clap::Parser as _;
use hostkeeper_config::daemon::{DaemonConfig, Sha256Hex};
use hostkeeper_coordinator::config::{Cli, Command, Parts, build};
use hostkeeper_coordinator::http::Surface;
use hostkeeper_coordinator::listen::{Listener, MAX_CONNECTIONS, accept_tcp, serve};
use hostkeeper_coordinator::lock::LockGuard;
use hostkeeper_coordinator::service::Coordinator;
use hostkeeper_daemon::links::EnrollReach;
use hostkeeper_enroll::{
    Claims, ClaimsError, ClaimsSource, Enroller, Enrollment, OsEntropy, Outcome, PkiDir,
    Settings as EnrollSettings, SystemWallClock,
};
use hostkeeper_link::Lookup;
use hostkeeper_link::testing::{FakeClock, RecordingLog};
use hostkeeper_oidc::Roots;
use hostkeeper_oidc::testkit::{STATIC_ISSUER, config_text};
use hostkeeper_proto::hostkeeper::operator::v1 as op;
use prost::Message;
use rustls::pki_types::CertificateDer;
use support::Scratch;
use support::coordinated::OPERATOR;
use support::pki::{Ca, config};
use support::typed::call;

/// The name the daemon config gives the coordinator, and the one its server certificate is for.
const NAME: &str = "coordinator.example";

/// Each connection and call of the client: an address that never answers holds a dial for its
/// share, half of this with two addresses to try.
const TIMEOUT: Duration = Duration::from_secs(4);

/// How long the coordinator waits for a client, as its own default.
const PATIENCE: Duration = Duration::from_secs(10);

const APPROVE: &str = "/hostkeeper.operator.v1.Enrollment/Approve";
const LIST_PENDING: &str = "/hostkeeper.operator.v1.Enrollment/List";

/// A coordinator with enrollment, its heartbeat listener served on the test's runtime for as long
/// as it lives.
struct Served {
    coordinator: Arc<Coordinator>,
    addr: SocketAddr,
    _runtime: tokio::runtime::Runtime,
    _lock: LockGuard,
}

impl Served {
    /// The coordinator over the files of `dir`, its CA the key `ca_key` (made at this start when
    /// there is none), its server certificate issued for `name`.
    fn start(dir: &Path, ca_key: &Path, name: &str) -> Served {
        let start = dir.join("start");
        std::fs::create_dir_all(&start).expect("the directory of the start's files");
        let put = |file: &str, text: &str, mode: u32| -> std::ffi::OsString {
            let path = start.join(file);
            std::fs::write(&path, text).expect("written");
            std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(mode))
                .expect("its mode");
            path.into_os_string()
        };
        let listener = Ca::new("private listener CA").coordinator();
        let args: Vec<std::ffi::OsString> = vec![
            "hostkeeper-coordinator".into(),
            "serve".into(),
            // Documentation addresses: the test binds the heartbeat listener itself, and the
            // private listener is never bound.
            "--heartbeat-listen".into(),
            "192.0.2.1:1".into(),
            "--private-listen".into(),
            "192.0.2.1:2".into(),
            "--tls-cert".into(),
            put("tls.pem", &listener.cert_pem, 0o644),
            "--tls-key".into(),
            put("tls.key", &listener.key_pem, 0o600),
            "--client-ca".into(),
            put("ca.pem", &Ca::new("farm CA").pem, 0o644),
            "--state-file".into(),
            start.join("desired.json").into_os_string(),
            "--oidc-config".into(),
            put("oidc.toml", &config_text(STATIC_ISSUER), 0o644),
            "--operator-token-file".into(),
            put("operator.token", OPERATOR, 0o600),
            "--legacy-service".into(),
            "kbf".into(),
            "--enrollment-dir".into(),
            dir.join("enrollment").into_os_string(),
            "--ca-key-file".into(),
            ca_key.as_os_str().to_owned(),
            "--ca-init".into(),
            "--server-cert-file".into(),
            dir.join("server.pem").into_os_string(),
            "--server-name".into(),
            name.into(),
        ];
        let Command::Serve(flags) = Cli::try_parse_from(args).expect("the flags").command else {
            panic!("the verb is serve");
        };
        let roots = Roots::Given(vec![CertificateDer::from(Ca::new("issuer roots").der)]);
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("a runtime");
        let parts = {
            let _entered = runtime.enter();
            build(&flags, roots).expect("the coordinator starts")
        };
        let tcp = runtime
            .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
            .expect("a loopback socket");
        let addr = tcp.local_addr().expect("its address");
        let Parts {
            coordinator,
            heartbeat_tls,
            lock,
            ..
        } = parts;
        let listener = Listener {
            accept: accept_tcp(tcp),
            tls: heartbeat_tls,
            surface: Surface::Heartbeat,
        };
        runtime.spawn(serve(
            listener,
            Arc::clone(&coordinator),
            PATIENCE,
            MAX_CONNECTIONS,
        ));
        Served {
            coordinator,
            addr,
            _runtime: runtime,
            _lock: lock,
        }
    }

    /// The SHA-256 of the coordinator's CA, as a host's `ca_sha256` pins it.
    fn pin(&self) -> Sha256Hex {
        let ca = self
            .coordinator
            .enrollment()
            .expect("enrollment")
            .ca_bundle();
        Sha256Hex::parse(&ca.sha256_hex()).expect("a SHA-256")
    }

    /// The operator's call of `path` with `request`: the answer.
    fn rpc<R: Message + Default>(&self, path: &str, request: &impl Message) -> R {
        let (code, message, body) = call(
            &self.coordinator,
            Surface::Control,
            &None,
            path,
            Some(OPERATOR),
            &request.encode_to_vec(),
        );
        assert_eq!((code, message), (0, String::new()), "the call of {path}");
        R::decode(body.as_slice()).expect("an answer")
    }

    /// The operator approves the request `request_id` as the host `host-a`, in no group.
    fn approve(&self, request_id: &str) {
        let _approved: op::ApproveResponse = self.rpc(
            APPROVE,
            &op::ApproveRequest {
                request_id: request_id.to_owned(),
                key_sha256: request_id.to_owned(),
                host_id: "host-a".to_owned(),
                reason: "a host of an enrollment test".to_owned(),
                ..op::ApproveRequest::default()
            },
        );
    }

    /// The ids of the requests pending at the coordinator.
    fn pending(&self) -> Vec<String> {
        let listed: op::ListPendingResponse =
            self.rpc(LIST_PENDING, &op::ListPendingRequest::default());
        listed.requests.into_iter().map(|r| r.request_id).collect()
    }
}

/// What the name looks up to: the addresses it holds, or an error when it holds none. It keeps
/// each name and port it was asked.
struct Names {
    addrs: Option<Vec<SocketAddr>>,
    asked: Mutex<Vec<(String, u16)>>,
}

impl Names {
    fn new(addrs: Option<Vec<SocketAddr>>) -> Arc<Names> {
        Arc::new(Names {
            addrs,
            asked: Mutex::new(Vec::new()),
        })
    }

    fn asked(&self) -> Vec<(String, u16)> {
        self.asked.lock().expect("the questions").clone()
    }
}

impl Lookup for Names {
    fn lookup(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
        self.asked
            .lock()
            .expect("the questions")
            .push((host.to_owned(), port));
        self.addrs
            .clone()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no such name"))
    }
}

/// A host whose one claim is its machine id.
struct OneMachine;

impl ClaimsSource for OneMachine {
    fn claims(&self) -> Result<Claims, ClaimsError> {
        Ok(Claims {
            machine_id: Some("0123456789abcdef0123456789abcdef".to_owned()),
            ..Claims::default()
        })
    }
}

/// The daemon config of a host: the coordinator by [`NAME`] on `port`, `coordinator_ip`
/// 127.0.0.1, its CA pinned to `pin`.
fn host_config(port: u16, pin: &Sha256Hex) -> DaemonConfig {
    let mut config = config(&format!("https://{NAME}:{port}"), pin.as_str());
    config.coordinator_ip = Some(IpAddr::V4(Ipv4Addr::LOCALHOST));
    config
}

/// The enroller of a host of `config` whose name looks up through `names`, its pki directory and
/// state directory under `dir`, its coordinator the client of [`EnrollReach`].
fn enroller(dir: &Path, config: &DaemonConfig, names: &Arc<Names>) -> Enroller {
    let state = dir.join("state");
    std::fs::create_dir_all(&state).expect("the state directory");
    let reach = EnrollReach::new(config, &state, Arc::new(RecordingLog::default()))
        .looking_up(Arc::clone(names) as Arc<dyn Lookup>);
    let store = PkiDir::new(&dir.join("pki"));
    let coordinator = reach
        .client(store.current_paths(), TIMEOUT)
        .expect("the client");
    let ports = hostkeeper_enroll::Ports {
        coordinator: Box::new(coordinator),
        store: Box::new(store),
        claims: Box::new(OneMachine),
        entropy: Box::new(OsEntropy),
        wall: Box::new(SystemWallClock),
        clock: Box::new(FakeClock::new(0, 0)),
        managed: None,
    };
    let settings = EnrollSettings {
        ca_sha256: config.ca_sha256.clone(),
        image: "hostkeeper-0.1.0".to_owned(),
    };
    Enroller::open(settings, ports).expect("the enroller opens")
}

/// The host of `enroller` enrolls at `served`: its first step posts its request, the operator
/// approves it, and its second step stores the certificate the coordinator issued.
fn enrolls(enroller: &mut Enroller, served: &Served) {
    assert_eq!(enroller.run_once().expect("the request"), Outcome::Pending);
    let Enrollment::Pending { key_sha256 } = enroller.enrollment() else {
        panic!("the request is pending: {:?}", enroller.enrollment());
    };
    assert_eq!(served.pending(), [key_sha256.as_str()]);
    served.approve(key_sha256.as_str());
    let enrolled = enroller.run_once().expect("the certificate");
    assert!(
        matches!(enrolled, Outcome::Enrolled(_)),
        "enrolled: {enrolled:?}"
    );
    assert!(served.pending().is_empty());
}

/// Catches an enrollment client that dials only the addresses the name looks up to (as it did
/// with `to_socket_addrs` and tonic's own connect): the name looks up to a loopback socket that
/// takes connections and never answers, and the client gives it its share, then goes on to
/// `coordinator_ip`, where the probe reads the pinned CA and the request, the unsigned and signed
/// polls reach the coordinator, so the host enrolls.
#[test]
fn a_host_whose_name_looks_up_to_an_address_that_never_answers_enrolls_through_coordinator_ip() {
    let scratch = Scratch::new("enroll-reach-silent");
    let served = Served::start(scratch.path(), &scratch.path().join("ca.key"), NAME);
    let silent = std::net::TcpListener::bind("127.0.0.1:0").expect("a socket that never answers");
    let names = Names::new(Some(vec![silent.local_addr().expect("its address")]));
    let config = host_config(served.addr.port(), &served.pin());
    let mut enroller = enroller(scratch.path(), &config, &names);
    enrolls(&mut enroller, &served);
    let asked = names.asked();
    assert!(!asked.is_empty());
    assert!(
        asked
            .iter()
            .all(|q| *q == (NAME.to_owned(), served.addr.port())),
        "{asked:?}"
    );
}

/// Catches an enrollment client that stops at, or trusts, an address whose certificate is of the
/// pinned CA but for another name than the config's: the name looks up to a coordinator of the
/// same CA whose certificate is for `other.example`; the probe and every call refuse it and go on
/// to `coordinator_ip`, and the impostor is sent no request.
#[test]
fn a_host_whose_name_looks_up_to_an_address_of_another_name_enrolls_through_coordinator_ip() {
    let scratch = Scratch::new("enroll-reach-other-name");
    let ca_key = scratch.path().join("ca.key");
    let served = Served::start(&scratch.path().join("real"), &ca_key, NAME);
    let impostor = Served::start(&scratch.path().join("impostor"), &ca_key, "other.example");
    assert_eq!(
        impostor.pin(),
        served.pin(),
        "the impostor holds the same CA"
    );
    let names = Names::new(Some(vec![impostor.addr]));
    let config = host_config(served.addr.port(), &served.pin());
    let mut enroller = enroller(scratch.path(), &config, &names);
    enrolls(&mut enroller, &served);
    assert!(
        impostor.pending().is_empty(),
        "the impostor was sent nothing"
    );
}

/// Catches a probe that accepts whatever CA `coordinator_ip` presents: the name looks up to
/// nothing, and `coordinator_ip` is a coordinator of another CA; the probe reads that CA, whose
/// SHA-256 is not `ca_sha256`, so the step fails saying so and no request is sent.
#[test]
fn the_probe_refuses_a_ca_that_is_not_the_pinned_one_reached_through_coordinator_ip() {
    let scratch = Scratch::new("enroll-reach-other-ca");
    let pinned = Served::start(
        &scratch.path().join("pinned"),
        &scratch.path().join("pinned.key"),
        NAME,
    );
    let other = Served::start(
        &scratch.path().join("other"),
        &scratch.path().join("other.key"),
        NAME,
    );
    assert_ne!(other.pin(), pinned.pin());
    let names = Names::new(None);
    let config = host_config(other.addr.port(), &pinned.pin());
    let mut enroller = enroller(scratch.path(), &config, &names);
    let refused = enroller.run_once().expect_err("another CA");
    assert_eq!(
        refused.to_string(),
        format!(
            "the coordinator presents a CA whose SHA-256 is {}, not the pinned ca_sha256; \
             nothing was sent",
            other.pin().as_str()
        )
    );
    assert_eq!(enroller.enrollment(), Enrollment::Unenrolled);
    assert!(other.pending().is_empty(), "nothing was sent");
    assert_eq!(names.asked(), [(NAME.to_owned(), other.addr.port())]);
}

/// Catches an enrollment client that hides why it dialed nothing: the name looks up to nothing
/// and the config gives no `coordinator_ip`, so the step fails saying the coordinator could not
/// be reached and why, as the heartbeat link says it.
#[test]
fn a_host_with_no_address_to_dial_says_the_coordinator_cannot_be_reached() {
    let scratch = Scratch::new("enroll-reach-nowhere");
    let pin = Sha256Hex::parse(&"00".repeat(32)).expect("a SHA-256");
    let mut config = host_config(8443, &pin);
    config.coordinator_ip = None;
    let names = Names::new(None);
    let mut enroller = enroller(scratch.path(), &config, &names);
    let refused = enroller.run_once().expect_err("no address");
    assert_eq!(
        refused.to_string(),
        format!(
            "the coordinator could not be reached: cannot read the CA of {NAME}:8443: the \
             coordinator could not be reached: entity not found"
        )
    );
    assert_eq!(names.asked(), [(NAME.to_owned(), 8443)]);
}
