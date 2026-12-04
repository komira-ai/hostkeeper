//! The coordinator under test: the real serve loop (`config::run`) over real loopback TCP with
//! mutual TLS, with a clock the test sets.
//!
//! `config::build_with` takes no clock, so this assembles the [`Parts`] that `run` serves by
//! hand, from the same pieces `build_with` uses for `serve` with the file store. What is the
//! coordinator's own: its stores (the state file, the operations file, the verdicts, the accounts
//! and the layout, in a scratch directory), its enrollment (a CA made at the start, the server
//! certificate of the heartbeat listener, the enrollment store), its quiet start and its
//! `--live-rollouts`, the TLS of both listeners, and the listeners. What the test hands it: the
//! clock, the operator's token, CI's allow-list with the testkit's static issuer and its static
//! keys (where `serve` fetches the issuer's keys over HTTPS), and the `--client-ca` file (a CA no
//! host uses, since every host's certificate is issued by the coordinator's enrollment).
//!
//! What it does not carry over from `build_with`:
//! - the state files are opened by their own stores and not as one backend, so the coordinator
//!   places hosts by host group once it holds a group and not from its start;
//! - the operations file keeps no facts, marker or record window, and enrollment has no cap on
//!   pending requests, no request lifetime and the default host certificate lifetime; enrollment
//!   dates its certificates by the system clock, not the test's;
//! - none of the settings that have no use here is given, each at its default: the OIDC clock
//!   skew and legacy service, the prefixes, the repository origin, discovery, the alert
//!   thresholds, the operator keys, the host prerequisites, the SSH CA, the console, the web app,
//!   the PROXY protocol, and the LAN and health listeners.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use hostkeeper_contract::pki::Ca;
use hostkeeper_coordinator::accounts::{AccountStore, accounts_path};
use hostkeeper_coordinator::backup::ops_path;
use hostkeeper_coordinator::config::{Parts, bind_tcp, run};
use hostkeeper_coordinator::desired::DesiredStore;
use hostkeeper_coordinator::enrollment::{Setup, StoreAt, os_random, pem, setup};
use hostkeeper_coordinator::layout::{LayoutStore, layout_path};
use hostkeeper_coordinator::lock::LockGuard;
use hostkeeper_coordinator::ops::OpsStore;
use hostkeeper_coordinator::service::{Clock, Coordinator as Core};
use hostkeeper_coordinator::services::Services;
use hostkeeper_coordinator::verdict_file::{VerdictFile, verdicts_path};
use hostkeeper_enrollment::enroll::poll_message;
use hostkeeper_enrollment::fs::RealFs;
use hostkeeper_enrollment::names::KeyHash;
use hostkeeper_enrollment::validity::SystemClock;
use hostkeeper_oidc::testkit::{
    STATIC_ISSUER, StaticKeys, clock as oidc_clock, config_text, jwks_of, keys, spent,
};
use hostkeeper_oidc::{AllowList, Verifier};
use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_client::CoordinatorClient;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_testkit::Scratch;
use hostkeeper_tls::{Alpn, ClientAuth, TlsFiles, TlsSource};
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, SigningKey};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

use super::api::{Api, Bearer, Group, REASON};
use super::host::{Host, dial};
use super::{OPERATOR, STARTED_AT};

/// What `serve` is started with besides the files: the flags a scenario varies.
#[derive(Clone, Debug)]
pub struct Spec {
    /// The text of a services definition (`Services::parse`) the coordinator also holds, as an
    /// in-process coordinator can; `serve` defines none, so none by default.
    pub services: Option<String>,
    /// `--live-rollouts`: how many packages may have a live rollout at once in the cluster.
    pub live_rollouts: usize,
    /// `--quiet-secs`: how long after its start the coordinator orders nothing, on its clock.
    pub quiet_secs: u64,
    /// The packages CI's token may set the desired version of (the `services` of the allow-list
    /// entry). The operator's token may set any.
    pub ci_services: Vec<String>,
}

impl Default for Spec {
    /// `--live-rollouts 1` and `--quiet-secs 30`, which `serve` defaults to, no services
    /// definition, and CI allowed to set no package.
    fn default() -> Self {
        Self {
            services: None,
            live_rollouts: 1,
            quiet_secs: 30,
            ci_services: Vec::new(),
        }
    }
}

impl Spec {
    /// The same start with `--live-rollouts n`.
    pub fn live_rollouts(mut self, n: usize) -> Self {
        self.live_rollouts = n;
        self
    }

    /// The same start also holding the services definition `text`.
    pub fn services(mut self, text: &str) -> Self {
        self.services = Some(text.to_owned());
        self
    }

    /// The same start letting CI's token set the desired version of each of `names`.
    pub fn ci_services(mut self, names: &[&str]) -> Self {
        self.ci_services = names.iter().map(|name| (*name).to_owned()).collect();
        self
    }

    /// The allow-list text of CI's token.
    fn allow_list(&self) -> String {
        let quoted: Vec<String> = self
            .ci_services
            .iter()
            .map(|n| format!("\"{n}\""))
            .collect();
        format!(
            "{}services = [{}]\n",
            config_text(STATIC_ISSUER),
            quoted.join(", ")
        )
    }
}

/// The clock of a coordinator that reads `seconds`, since the coordinator's start.
fn clock_of(seconds: &Arc<AtomicU64>) -> Clock {
    let seconds = Arc::clone(seconds);
    Arc::new(move || Duration::from_secs(seconds.load(Ordering::SeqCst)))
}

/// A running coordinator: its listeners, on loopback ports it was given by the system, and its
/// clock. It stops serving when it is dropped.
pub struct Coordinator {
    clock: Arc<AtomicU64>,
    heartbeat: SocketAddr,
    control: SocketAddr,
    ca_pem: String,
    control_ca_pem: String,
    dir: Scratch,
    task: JoinHandle<()>,
}

impl Coordinator {
    /// Starts a coordinator whose files are in a new scratch directory called `name`, past its
    /// start at the second [`STARTED_AT`] of its clock and within its quiet start: set the clock
    /// ([`Coordinator::at`]) past `quiet_secs` for it to order.
    pub async fn start(name: &str, spec: Spec) -> Coordinator {
        let dir = Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name)
            .expect("a scratch directory");
        let clock = Arc::new(AtomicU64::new(STARTED_AT));
        let at = |file: &str| dir.path().join(file);
        let write = |file: &str, text: &str| {
            let path = at(file);
            std::fs::write(&path, text).expect("a file written");
            path
        };

        // The stores of `serve --state-file`: one file each, beside the state file.
        let state = at("desired.json");
        let allow = spec.allow_list();
        let (oidc_now, _) = oidc_clock();
        let verifier = Verifier::new(
            AllowList::parse(&allow).expect("an allow-list"),
            Arc::new(StaticKeys(jwks_of(&[&keys()[0]]))),
            Duration::from_secs(30),
            oidc_now,
            spent(),
        );
        let mut coordinator = Core::new(
            DesiredStore::open(&state, None).expect("the desired state"),
            Arc::new(verifier),
            OPERATOR.to_owned(),
            clock_of(&clock),
        )
        .with_allow_list(&AllowList::parse(&allow).expect("an allow-list"), None)
        .with_quiet(Duration::from_secs(spec.quiet_secs))
        .with_live_rollouts(spec.live_rollouts)
        .with_ops(OpsStore::open(&ops_path(&state, None)).expect("the ops store"))
        .with_verdicts(VerdictFile::open(&verdicts_path(&state)).expect("the verdicts"))
        .with_accounts(AccountStore::open(&accounts_path(&state)).expect("the accounts"))
        .with_layout(LayoutStore::open(&layout_path(&state)).expect("the layout"));
        if let Some(text) = &spec.services {
            coordinator = coordinator.with_services(Services::parse(text).expect("services"));
        }

        // Enrollment, as `serve --enrollment-dir --ca-key-file --ca-init --server-cert-file
        // --server-name localhost` makes it.
        let ca_key = at("ca.key");
        let server_cert = at("server.pem");
        let enrollment_dir = at("enrollment");
        let names = vec!["localhost".to_owned()];
        let enrollment = setup(
            Arc::new(RealFs),
            &Setup {
                store: StoreAt::Dir(&enrollment_dir),
                ca_key: &ca_key,
                ca_init: true,
                server_cert: &server_cert,
                server_names: &names,
                server_ips: &[],
            },
            Arc::new(SystemClock),
            os_random(),
        )
        .expect("enrollment starts")
        .with_host_role_uri_prefix(coordinator.prefixes().host_role());
        let ca_der = enrollment.ca_bundle().certificate_der().to_vec();
        let client = ClientAuth {
            optional: true,
            extra_roots: vec![ca_der.clone()],
        };
        coordinator = coordinator.with_enrollment(Arc::new(enrollment));
        coordinator.record_unrecorded();

        // The TLS of the two listeners.
        let reload = Duration::from_secs(3_600);
        let served = TlsFiles {
            cert: server_cert.clone(),
            key: server_cert,
            client_ca: Some(write("farm-ca.pem", &Ca::new("farm CA").expect("a CA").pem)),
        };
        let heartbeat_tls =
            TlsSource::files_with("heartbeat", served, reload, Alpn::H2AndHttp1, client)
                .expect("the heartbeat listener's TLS");
        let private = Ca::new("private listener CA").expect("a CA");
        let leaf = private.server("localhost").expect("a server certificate");
        let control_tls = TlsSource::files(
            "control",
            TlsFiles {
                cert: write("tls.pem", &leaf.cert_pem),
                key: write("tls.key", &leaf.key_pem),
                client_ca: None,
            },
            reload,
        )
        .expect("the private listener's TLS");

        let parts = Parts {
            coordinator: Arc::new(coordinator),
            heartbeat_tls,
            control_tls,
            heartbeat_listen: "127.0.0.1:0".parse().expect("an address"),
            heartbeat_proxies: Vec::new(),
            control_listen: "127.0.0.1:0".parse().expect("an address"),
            lan_listen: None,
            health_listen: None,
            reload,
            lock: LockGuard::new(()),
        };
        let (bound_tx, bound_rx) = oneshot::channel();
        let task = tokio::spawn(async move {
            let _ = run(parts, bind_tcp, move |bound| {
                let _ = bound_tx.send(bound);
            })
            .await;
        });
        let bound = bound_rx.await.expect("the coordinator bound its listeners");
        Coordinator {
            clock,
            heartbeat: bound.heartbeat,
            control: bound.control,
            ca_pem: pem("CERTIFICATE", &ca_der),
            control_ca_pem: private.pem,
            dir,
            task,
        }
    }

    /// Sets the coordinator's clock to `secs` seconds since its start.
    pub fn at(&self, secs: u64) {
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

    /// The operator, calling the private listener with the operator's token.
    pub fn operator(&self) -> Api {
        Api::new(self.control, &self.control_ca_pem, Bearer::of(OPERATOR))
    }

    /// CI, calling the private listener with a token of the allow-list (a new one for each call).
    pub fn ci(&self) -> Api {
        Api::new(self.control, &self.control_ca_pem, Bearer::Ci)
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

impl Drop for Coordinator {
    fn drop(&mut self) {
        self.task.abort();
    }
}
