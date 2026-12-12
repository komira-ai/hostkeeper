//! The coordinator under test: its test build, taken by path (role `coordinator`,
//! [`crate::programs`]) and started as a process of its own, `serve` over real loopback TCP with
//! mutual TLS and its file store, with a clock the test sets.
//!
//! The test build is the coordinator's binary with `--clock-file`
//! (`hostkeeper_contract::coordinator_build`): the test writes the seconds of the coordinator's
//! clock to that file, and the coordinator reads it whenever it reads its clock. Every other
//! flag is `serve`'s own, the files it reads in a scratch directory: its state file (the operations
//! file, the verdicts, the accounts and the layout beside it), its enrollment (a CA made at the
//! start with `--ca-init`, the server certificate of the heartbeat listener for `localhost`, the
//! enrollment store), the operator's token file, the allow-list of CI's tokens (no scenario
//! presents one), the `--client-ca` file (a CA no host uses, since every host's certificate is
//! issued by the coordinator's enrollment), the private listener's certificate, `--live-rollouts`
//! and `--quiet-secs`. Both listeners are bound to `127.0.0.1` port 0, and the start line the
//! coordinator prints says where they are.
//!
//! What a test reads of it goes over its wire; nothing reads its memory or its files.

use std::fs;
use std::net::SocketAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use hostkeeper_contract::coordinator_build::{CLOCK_FLAG, set};
use hostkeeper_contract::pki::Ca;
use hostkeeper_coordinator::enrollment::pem;
use hostkeeper_enrollment::enroll::poll_message;
use hostkeeper_enrollment::names::KeyHash;
use hostkeeper_oidc::testkit::{STATIC_ISSUER, config_text};
use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_client::CoordinatorClient;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_testkit::Scratch;
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, SigningKey};

use super::api::{Api, Bearer, Group, REASON};
use super::host::{Host, dial};
use super::{OPERATOR, STARTED_AT};
use crate::child::Child;
use crate::programs;

/// What `serve` is started with besides the files: the flags a scenario varies.
#[derive(Clone, Debug)]
pub struct Spec {
    /// `--live-rollouts`: how many packages may have a live rollout at once in the cluster.
    pub live_rollouts: usize,
    /// `--quiet-secs`: how long after its start the coordinator orders nothing, on its clock.
    pub quiet_secs: u64,
}

impl Default for Spec {
    /// `--live-rollouts 1` and `--quiet-secs 30`, which `serve` defaults to.
    fn default() -> Self {
        Self {
            live_rollouts: 1,
            quiet_secs: 30,
        }
    }
}

impl Spec {
    /// The same start with `--live-rollouts n`.
    pub fn live_rollouts(mut self, n: usize) -> Self {
        self.live_rollouts = n;
        self
    }
}

/// A running coordinator: its process, its listeners, on loopback ports it was given by the
/// system, and its clock. It is killed when it is dropped.
pub struct Coordinator {
    clock: AtomicU64,
    clock_file: PathBuf,
    heartbeat: SocketAddr,
    control: SocketAddr,
    ca_pem: String,
    control_ca_pem: String,
    program: PathBuf,
    child: Child,
    dir: Scratch,
}

/// Writes `text` to `path` with the mode `mode`.
fn put(path: &Path, text: &str, mode: u32) {
    fs::write(path, text).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
}

/// The address `key` (`heartbeat=` or `control=`) of the start line `line`.
fn bound(line: &str, key: &str) -> SocketAddr {
    line.split(' ')
        .find_map(|word| word.strip_prefix(key))
        .and_then(|addr| addr.parse().ok())
        .unwrap_or_else(|| panic!("no {key} in the start line {line:?}"))
}

impl Coordinator {
    /// Starts the coordinator under test, its files in a new scratch directory called `name`,
    /// at the second [`STARTED_AT`] of its clock and within its quiet start: set the clock
    /// ([`Coordinator::at`]) past `quiet_secs` for it to order. Returns once it has printed its
    /// start line, its listeners bound.
    pub async fn start(name: &str, spec: Spec) -> Coordinator {
        Coordinator::start_program(name, spec, &programs::under_test("coordinator"))
    }

    /// [`Coordinator::start`] of the program at `program`.
    pub fn start_program(name: &str, spec: Spec, program: &Path) -> Coordinator {
        let dir = Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name)
            .expect("a scratch directory");
        let at = |file: &str| dir.path().join(file);
        let text = |file: &str| at(file).display().to_string();

        let clock_file = at("clock");
        set(&clock_file, STARTED_AT).expect("the clock file");
        for sub in ["state", "ca", "enrollment"] {
            fs::create_dir(at(sub)).expect("a directory of the coordinator");
            fs::set_permissions(at(sub), fs::Permissions::from_mode(0o700)).expect("its mode");
        }
        put(&at("operator.token"), OPERATOR, 0o600);
        // CI's allow-list, which `serve` requires: the testkit's issuer, allowed to set no
        // package's desired version.
        put(
            &at("oidc.toml"),
            &format!("{}services = []\n", config_text(STATIC_ISSUER)),
            0o644,
        );
        put(
            &at("farm-ca.pem"),
            &Ca::new("farm CA").expect("a CA").pem,
            0o644,
        );
        let private = Ca::new("private listener CA").expect("a CA");
        let leaf = private.server("localhost").expect("a server certificate");
        put(&at("tls.pem"), &leaf.cert_pem, 0o644);
        put(&at("tls.key"), &leaf.key_pem, 0o600);

        let args: Vec<String> = [
            "serve",
            CLOCK_FLAG,
            &text("clock"),
            "--heartbeat-listen",
            "127.0.0.1:0",
            "--private-listen",
            "127.0.0.1:0",
            "--tls-cert",
            &text("tls.pem"),
            "--tls-key",
            &text("tls.key"),
            "--client-ca",
            &text("farm-ca.pem"),
            "--state-file",
            &text("state/desired.json"),
            "--oidc-config",
            &text("oidc.toml"),
            "--operator-token-file",
            &text("operator.token"),
            "--enrollment-dir",
            &text("enrollment"),
            "--ca-key-file",
            &text("ca/ca.key"),
            "--ca-init",
            "--server-cert-file",
            &text("ca/server.pem"),
            "--server-name",
            "localhost",
            "--live-rollouts",
            &spec.live_rollouts.to_string(),
            "--quiet-secs",
            &spec.quiet_secs.to_string(),
            "--drain-delay-secs",
            "0",
        ]
        .map(String::from)
        .to_vec();
        let mut child = Child::start("coordinator", program, &args, dir.path());
        let line = loop {
            let line = child.line();
            if line.starts_with("hostkeeper-coordinator ") {
                break line;
            }
        };
        // The enrollment CA's certificate, DER, beside its key: what a host trusts the
        // heartbeat listener by.
        let ca_der = fs::read(at("ca/ca.key.cert")).expect("the enrollment CA's certificate");
        Coordinator {
            clock: AtomicU64::new(STARTED_AT),
            heartbeat: bound(&line, "heartbeat="),
            control: bound(&line, "control="),
            ca_pem: pem("CERTIFICATE", &ca_der),
            control_ca_pem: private.pem,
            program: program.to_owned(),
            clock_file,
            child,
            dir,
        }
    }

    /// Sets the coordinator's clock to `secs` seconds since its start.
    pub fn at(&self, secs: u64) {
        set(&self.clock_file, secs).expect("the clock file");
        self.clock.store(secs, Ordering::SeqCst);
    }

    /// The seconds the coordinator's clock reads.
    pub fn now(&self) -> u64 {
        self.clock.load(Ordering::SeqCst)
    }

    /// Where the heartbeat listener is (loopback, the port the system gave).
    pub fn heartbeat_addr(&self) -> SocketAddr {
        self.heartbeat
    }

    /// Where the private listener is (loopback, the port the system gave).
    pub fn control_addr(&self) -> SocketAddr {
        self.control
    }

    /// The scratch directory of the coordinator's files.
    pub fn dir(&self) -> &Path {
        self.dir.path()
    }

    /// The program under test this coordinator runs.
    pub fn program(&self) -> &Path {
        &self.program
    }

    /// The process id of the coordinator.
    pub fn pid(&self) -> u32 {
        self.child.pid()
    }

    /// The operator, calling the private listener with the operator's token.
    pub fn operator(&self) -> Api {
        Api::new(self.control, &self.control_ca_pem, Bearer::of(OPERATOR))
    }

    /// The operator puts `group` (or replaces the group of its name).
    pub async fn put_group(&self, group: Group) {
        self.operator().put_group(&group).await;
    }

    /// A host `host` on `platform` enrolls and is approved into the host group `group`, which
    /// the operator has put: the host posts its request (`Enroll`), the operator approves it
    /// into the group (`Enrollment.Approve`) and the host polls (`Poll`, signed by its key) for
    /// the certificate the coordinator issues it. The host has sent no heartbeat.
    pub async fn enroll(&self, host: &str, group: &str, platform: agent::Platform) -> Host {
        let key = KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256).expect("a key");
        let mut params = CertificateParams::default();
        params.distinguished_name = DistinguishedName::new();
        params
            .distinguished_name
            .push(DnType::CommonName, "host:pending");
        let csr_der = params
            .serialize_request(&key)
            .expect("a CSR")
            .der()
            .to_vec();

        let mut anonymous = CoordinatorClient::new(dial(self.heartbeat, &self.ca_pem, None));
        let posted = anonymous
            .enroll(agent::EnrollRequest {
                csr_der,
                claims: Some(agent::Claims {
                    machine_id: format!("machine-{host}"),
                    ..agent::Claims::default()
                }),
                ..agent::EnrollRequest::default()
            })
            .await
            .unwrap_or_else(|status| panic!("Enroll of {host}: {status}"))
            .into_inner();

        self.operator()
            .enrollment()
            .approve(proto::ApproveRequest {
                request_id: posted.request_id.clone(),
                key_sha256: posted.request_id.clone(),
                host_id: host.to_owned(),
                reason: REASON.to_owned(),
                host_group: group.to_owned(),
                ..proto::ApproveRequest::default()
            })
            .await
            .unwrap_or_else(|status| panic!("Enrollment.Approve of {host} into {group}: {status}"));

        let request_id = KeyHash::from_hex(&posted.request_id).expect("a request id");
        let nonce = anonymous
            .poll(agent::PollRequest {
                request_id: posted.request_id.clone(),
                ..agent::PollRequest::default()
            })
            .await
            .unwrap_or_else(|status| panic!("Poll of {host}: {status}"))
            .into_inner()
            .nonce;
        let signature = key
            .sign(&poll_message(&request_id, &nonce))
            .expect("a signature");
        let issued = anonymous
            .poll(agent::PollRequest {
                request_id: posted.request_id,
                nonce,
                signature,
            })
            .await
            .unwrap_or_else(|status| panic!("the signed Poll of {host}: {status}"))
            .into_inner();
        assert_eq!(
            issued.state,
            agent::PollState::Issued as i32,
            "{host} was not issued its certificate"
        );
        Host {
            id: host.to_owned(),
            group: group.to_owned(),
            platform,
            cert_pem: pem("CERTIFICATE", &issued.certificate_der),
            key_pem: key.serialize_pem(),
            ca_pem: self.ca_pem.clone(),
        }
    }

    /// [`Coordinator::enroll`] of a Linux host on `linux-x86_64`.
    pub async fn enroll_linux(&self, host: &str, group: &str) -> Host {
        self.enroll(host, group, agent::Platform::LinuxX8664).await
    }

    /// [`Coordinator::enroll`] of a Mac on `darwin-arm64`.
    pub async fn enroll_mac(&self, host: &str, group: &str) -> Host {
        self.enroll(host, group, agent::Platform::DarwinArm64).await
    }
}
