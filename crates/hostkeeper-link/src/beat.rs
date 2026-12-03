//! The heartbeat: what the daemon says of the host and of every service installed on it, the
//! features it announces, and the bound a heartbeat keeps (design 11, items 3 and 10).
//!
//! **The bound.** A heartbeat lists at most [`MAX_SERVICES_PER_HEARTBEAT`] services, the one
//! limit of `hostkeeper-proto`, and is at most [`MAX_HEARTBEAT_BYTES`] as JSON with the wire's
//! names ([`Heartbeat::encoded_len`]). [`fit`] keeps it: a heartbeat with more services is
//! refused, never cut short; one with too many bytes loses its optional facts, a group at a
//! time in the order of [`DROP_ORDER`] (the host health's memory devices, source states and
//! filesystems, then the services' health bodies and restarts, then the Remote Login probe, then
//! the health detail, then the deferral detail, then the observer's detail, then the last
//! verdicts' log tails), then sends fewer host health records, and is refused when that is not
//! enough. The service, its version, its health, the update running and the last verdict (but its
//! log tail) are never dropped, nor are the host's clock and certificate facts ([`Heartbeat::sent_unix`],
//! [`Heartbeat::renewal`]), whose one text is at most
//! [`hostkeeper_wire::wire::MAX_RENEW_ERROR`] bytes, nor its trusted root
//! ([`Heartbeat::trusted_root`]). The trusted root goes out on the gRPC route only (the JSON
//! route is frozen), but counts toward the bound on both, as `trusted_root_age_secs` and
//! `trusted_root_reason`. The installers ([`Heartbeat::installers`]) are counted the same way, as
//! `installers`; a service's `installer` ([`ServiceFacts::installer`]), the repositories report
//! ([`Heartbeat::repositories`]) and the facts generation ([`Heartbeat::facts_generation`])
//! likewise. A Mac's Remote Login probe ([`Heartbeat::remote_login_probe`]) is counted too, and is
//! the first optional fact dropped. The operator keys report ([`Heartbeat::operator_keys`], as
//! `operator_keys`: a digest and two texts of at most [`crate::MAX_KEYS_REASON`] bytes each) is
//! counted and never dropped: it is not in [`DROP_ORDER`]. The host prerequisites report
//! ([`Heartbeat::prerequisites`], as `prerequisites`: a digest, a refusal and one state for each of
//! at most 16 names held; only a name this release knows carries a version or a reason, so with
//! the one it knows the report is a few hundred bytes and at most about 4 KiB) is counted and
//! never dropped either. The host's BMC ([`Heartbeat::bmc`], as `bmc`: an address and a MAC) is
//! counted and never dropped, and so is its serial console baseline ([`Heartbeat::serial_console`],
//! as `serial_console`: a port, a state and a detail). The host's maintenance report ([`Heartbeat::maintenance`], as `maintenance`: the
//! daemon's own message, at most about 5 KiB) is counted and never dropped. The host's hardware
//! health ([`Heartbeat::health`], as `health`: the daemon's own message, at most
//! [`hostkeeper_proto::health::MAX_HEALTH_BYTES`] encoded) is counted too: its memory devices,
//! source states and filesystems are the first group dropped, and its records the last thing given up, from the
//! least severe and newest, each left for a later heartbeat; the rest of it is never dropped.

use hostkeeper_config::names::{ServiceName, Version};
pub use hostkeeper_proto::MAX_SERVICES_PER_HEARTBEAT;
use hostkeeper_proto::hostkeeper::agent::v1::{HostHealth, MaintenanceReport, ServiceRestarts};
use serde_json::{Map, Value, json};

use crate::bmc::BmcReport;
use crate::full_disk_access::FullDiskAccess;
use crate::health::{health_json, restarts_json};
use crate::host_ssh::SshReport;
use crate::maintenance::maintenance_json;
use crate::names::Reason;
use crate::operator_keys::KeysReport;
use crate::order::{DeferredReport, OrderResult};
use crate::ports::{Drift, HeldHalt, RecordedDeferrals};
use crate::prerequisites::PrerequisitesReport;
use crate::probe::RemoteLoginProbe;
use crate::repositories::RepositoriesReport;
use crate::serial_console::SerialConsoleReport;

/// The most bytes of a heartbeat: its JSON on the JSON route, its encoded message on the gRPC one.
pub const MAX_HEARTBEAT_BYTES: usize = 16 * 1024;

/// The name the daemon gives itself in `agent`.
pub const AGENT_NAME: &str = "hostkeeper";

/// A feature of the coordinator's side that the daemon can use, by its wire name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Feature {
    /// `deferred-v1`: report a deferral, and decline its target until the retry time.
    DeferredV1,
    /// `halt-v1`: report a halt as one, and keep the clear generations of the reply.
    HaltV1,
    /// `heartbeat-v2`: the heartbeat lists every service installed. The daemon always does, so
    /// nothing it does depends on the coordinator advertising it.
    HeartbeatV2,
    /// `forced-v1`: run the forced update.
    ForcedV1,
    /// `order-v1`: the JSON route's update answer carries the order's id, try and package
    /// digest, and the heartbeat's top level is the daemon itself, never a legacy service.
    OrderV1,
    /// `verdict-acks-v1`: the coordinator names the verdicts it has stored, by service, order
    /// id and try, and reads a service entry with no verdict as still reporting the last one
    /// it acknowledged.
    VerdictAcksV1,
    /// `grpc-v1`: the coordinator serves the heartbeat as gRPC over HTTP/2 on its heartbeat
    /// listener; the daemon uses it for the next heartbeat.
    GrpcV1,
    /// `install-v1`: the daemon runs the `install` and `uninstall` orders of the gRPC route
    /// ([`crate::Verb::Install`], [`crate::Verb::Uninstall`]). It says what the loop takes, not
    /// what the coordinator serves: the loop runs these orders whatever the reply advertises.
    InstallV1,
    /// `abort-v1`: the daemon runs the `abort` order of the gRPC route ([`crate::Verb::Abort`]),
    /// beside the order it stops. Like `install-v1`, it says what the loop takes.
    AbortV1,
    /// `clear-record-v1`: the daemon runs the `clear_record` order of the gRPC route
    /// ([`crate::Verb::ClearRecord`]) and reports its verdict. Like `install-v1`, it says what
    /// the loop takes.
    ClearRecordV1,
    /// `target-v1`: the daemon takes the `target` entry of an `update`, `force` or `install` of
    /// the gRPC route ([`crate::Entry`]) and lists its `installers` in the heartbeat. Like
    /// `install-v1`, it says what the loop takes.
    TargetV1,
    /// `repositories-v1`: the daemon writes the repository sets the coordinator sends
    /// ([`crate::PushedSet`]) and reports what it holds ([`crate::RepositoriesReport`]). Unlike
    /// the others it is announced only by a daemon with a repository configuration to manage
    /// (not a Mac): it is not in [`ANNOUNCED`], and the loop adds it ([`REPOSITORIES`]).
    RepositoriesV1,
    /// `facts-v1`: the daemon writes the host's facts the coordinator sends
    /// ([`crate::PushedFacts`]) to its facts file before it acts on the order of the same reply,
    /// and reports the generation the file holds ([`Heartbeat::facts_generation`]). Like
    /// `repositories-v1` it is announced only by a daemon with a facts file ([`crate::FactsSink`]):
    /// the loop adds it ([`FACTS`]).
    FactsV1,
    /// `private-repository-v1`: the daemon reads the files of a private repository from the
    /// coordinator ([`crate::CoordinatorGet`]), so the coordinator may send it a private
    /// repository entry and a package of one. Announced by a daemon with a repository sink and
    /// by one the wiring says reads them another way (a Mac); not in [`ANNOUNCED`].
    PrivateRepositoryV1,
    /// `operator-keys-v1`: the daemon writes the operator keys the coordinator sends
    /// ([`crate::PushedKeys`]) to the managed block of its login account's `authorized_keys`
    /// and reports what it holds ([`crate::KeysReport`]). Like `facts-v1` it is announced only
    /// by a daemon with a sink for them ([`crate::OperatorKeysSink`]): the loop adds it
    /// ([`OPERATOR_KEYS`]).
    OperatorKeysV1,
    /// `ssh-v1`: the daemon sets sshd up from the SSH access the coordinator sends
    /// ([`crate::PushedSsh`]) and reports what came of it ([`Heartbeat::ssh`]). Like `facts-v1`
    /// it is announced only by a daemon with an SSH sink ([`crate::SshSink`]): the loop adds it
    /// ([`SSH`]).
    SshV1,
    /// `prerequisites-v1`: the daemon makes sure of the host prerequisites the coordinator sends
    /// ([`crate::PushedPrerequisites`]) and reports where each stands
    /// ([`crate::PrerequisitesReport`]). Like `operator-keys-v1` it is announced only by a daemon
    /// with a sink for them ([`crate::PrerequisitesSink`]): the loop adds it ([`PREREQUISITES`]).
    PrerequisitesV1,
    /// `maintenance-v1`: the daemon reports its host's maintenance report and takes the
    /// `maintain` order. A daemon with a [`crate::MaintenanceSource`] and a
    /// [`crate::MaintainSink`] announces it, like `ssh-v1` only once the coordinator advertised
    /// it, reports what the source gives and hands the order to the sink ([`MAINTENANCE`]); it is
    /// not in [`ANNOUNCED`].
    MaintenanceV1,
    /// `host-health-v1`: the daemon reports its host's hardware health ([`Heartbeat::health`])
    /// and drops the records the coordinator names written (`HeartbeatResponse.health_written`,
    /// [`crate::Reply::health_written`]). Announced, like `maintenance-v1`, only once the
    /// coordinator advertised it, by a daemon with a [`crate::HostHealthSource`]; no coordinator
    /// of this release advertises it. Not in [`ANNOUNCED`].
    HostHealthV1,
    /// `force-rollback-v1`: the daemon takes the `force_rollback` order, the hooked update to a
    /// version below the one it runs, which the coordinator sends for a desired version set back.
    /// Announced, like `maintenance-v1`, only once the coordinator advertised it, so that the
    /// names sent to a coordinator of a release before `ssh-v1` stay within the 16 it reads; not
    /// in [`ANNOUNCED`] ([`FORCE_ROLLBACK`]).
    ForceRollbackV1,
}

/// The features every heartbeat announces, in this order. Each names something the loop does:
/// `install-v1`, `abort-v1`, `clear-record-v1` and `target-v1` are here because [`crate::Heartbeater`] hands
/// those orders to the executor.
pub const ANNOUNCED: [Feature; 11] = [
    Feature::DeferredV1,
    Feature::HaltV1,
    Feature::HeartbeatV2,
    Feature::ForcedV1,
    Feature::OrderV1,
    Feature::VerdictAcksV1,
    Feature::GrpcV1,
    Feature::InstallV1,
    Feature::AbortV1,
    Feature::ClearRecordV1,
    Feature::TargetV1,
];

/// The feature a daemon with a [`crate::RepositorySink`] announces after [`ANNOUNCED`].
pub const REPOSITORIES: Feature = Feature::RepositoriesV1;

/// The feature a daemon with a [`crate::FactsSink`] announces after [`ANNOUNCED`] (and
/// [`REPOSITORIES`], when it announces that).
pub const FACTS: Feature = Feature::FactsV1;
/// The feature a daemon that reads private repositories announces after [`REPOSITORIES`].
pub const PRIVATE_REPOSITORY: Feature = Feature::PrivateRepositoryV1;
/// The feature a daemon with a [`crate::OperatorKeysSink`] announces after [`PRIVATE_REPOSITORY`].
pub const OPERATOR_KEYS: Feature = Feature::OperatorKeysV1;
/// The feature a daemon with a [`crate::PrerequisitesSink`] announces after [`OPERATOR_KEYS`].
pub const PREREQUISITES: Feature = Feature::PrerequisitesV1;
/// The feature a daemon with an [`crate::SshSink`] announces last, after [`PREREQUISITES`].
pub const SSH: Feature = Feature::SshV1;
/// The feature a daemon with a [`crate::MaintenanceSource`] announces to a coordinator that
/// advertises it, after [`SSH`].
pub const MAINTENANCE: Feature = Feature::MaintenanceV1;
/// The feature a daemon that reads its host's hardware health announces to a coordinator that
/// advertises it, after [`MAINTENANCE`].
pub const HOST_HEALTH: Feature = Feature::HostHealthV1;
/// The feature every daemon announces to a coordinator that advertises it, after
/// [`HOST_HEALTH`]: the loop hands a `force_rollback` order to the executor.
pub const FORCE_ROLLBACK: Feature = Feature::ForceRollbackV1;

impl Feature {
    /// Its wire name.
    pub const fn as_str(self) -> &'static str {
        match self {
            Feature::DeferredV1 => "deferred-v1",
            Feature::HaltV1 => "halt-v1",
            Feature::HeartbeatV2 => "heartbeat-v2",
            Feature::ForcedV1 => "forced-v1",
            Feature::OrderV1 => hostkeeper_wire::wire::ORDER_FEATURE,
            Feature::VerdictAcksV1 => "verdict-acks-v1",
            Feature::GrpcV1 => "grpc-v1",
            Feature::InstallV1 => "install-v1",
            Feature::AbortV1 => "abort-v1",
            Feature::ClearRecordV1 => "clear-record-v1",
            Feature::TargetV1 => "target-v1",
            Feature::RepositoriesV1 => "repositories-v1",
            Feature::FactsV1 => "facts-v1",
            Feature::PrivateRepositoryV1 => "private-repository-v1",
            Feature::OperatorKeysV1 => "operator-keys-v1",
            Feature::SshV1 => "ssh-v1",
            Feature::PrerequisitesV1 => "prerequisites-v1",
            Feature::MaintenanceV1 => "maintenance-v1",
            Feature::HostHealthV1 => "host-health-v1",
            Feature::ForceRollbackV1 => "force-rollback-v1",
        }
    }

    /// The feature of a wire name; none for a name the daemon does not know.
    pub fn parse(name: &str) -> Option<Feature> {
        ANNOUNCED
            .into_iter()
            .chain([
                REPOSITORIES,
                FACTS,
                PRIVATE_REPOSITORY,
                OPERATOR_KEYS,
                PREREQUISITES,
                SSH,
                MAINTENANCE,
                HOST_HEALTH,
                FORCE_ROLLBACK,
            ])
            .find(|feature| feature.as_str() == name)
    }
}

/// The features the coordinator's last reply advertised: none until a reply came, and none
/// from a coordinator that advertises nothing, which is then served the old shapes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Features(Vec<Feature>);

impl Features {
    pub fn of(advertised: &[Feature]) -> Features {
        Features(advertised.to_vec())
    }

    pub fn has(&self, feature: Feature) -> bool {
        self.0.contains(&feature)
    }
}

/// The platforms releases are built for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Platform {
    LinuxX86_64,
    LinuxArm64,
    DarwinArm64,
}

impl Platform {
    /// Its wire name.
    pub const fn as_str(self) -> &'static str {
        match self {
            Platform::LinuxX86_64 => "linux-x86_64",
            Platform::LinuxArm64 => "linux-arm64",
            Platform::DarwinArm64 => "darwin-arm64",
        }
    }
}

/// Whether a service serves what it should.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Health {
    Healthy,
    /// It does not, or the observer cannot tell.
    Unhealthy,
    /// It is installed and has never run.
    Absent,
}

impl Health {
    /// Its wire name.
    pub const fn as_str(self) -> &'static str {
        match self {
            Health::Healthy => "healthy",
            Health::Unhealthy => "unhealthy",
            Health::Absent => "absent",
        }
    }
}

/// The state of a service's units, as the service manager reports it (design 5.8).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Liveness {
    Running,
    Stopped,
    Transitioning,
    Absent,
    /// The observation failed; never read as absent or stopped.
    Unobserved,
    /// The package names no units to run.
    Unmonitored,
}

impl Liveness {
    /// Its word in a heartbeat.
    pub const fn as_str(self) -> &'static str {
        match self {
            Liveness::Running => "running",
            Liveness::Stopped => "stopped",
            Liveness::Transitioning => "transitioning",
            Liveness::Absent => "absent",
            Liveness::Unobserved => "unobserved",
            Liveness::Unmonitored => "unmonitored",
        }
    }
}

/// What the observer saw beyond the health: the optional observer detail of a heartbeat.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Observed {
    pub liveness: Liveness,
    /// The version the observer confirmed running; none when it could not tell.
    pub version: Option<Version>,
}

impl Observed {
    /// The detail as JSON.
    pub fn to_json(&self) -> Value {
        json!({
            "liveness": self.liveness.as_str(),
            "version": self.version.as_ref().map(Version::as_str),
        })
    }
}

/// What the heartbeat says of one installed service.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServiceFacts {
    pub name: ServiceName,
    /// The version the host runs, from the step record.
    pub version: Version,
    pub health: Health,
    /// The target of the update running now; none when none runs.
    pub updating: Option<Version>,
    /// The verdict not yet acknowledged.
    pub last_update: Option<OrderResult>,
    /// Optional: the deferral, while its retry time is ahead and the coordinator advertised
    /// `deferred-v1`.
    pub deferred: Option<DeferredReport>,
    /// Optional: why the health is what it is.
    pub health_detail: Option<String>,
    /// Optional: the observer's detail.
    pub observed: Option<Observed>,
    /// The try the service's step record holds, sent in every heartbeat; none when the service
    /// has no step record, or its record names no try.
    pub record_try: Option<u64>,
    /// The installer the service's installed release came through; none for
    /// `hostkeeper-archive`, and for a service with no step record. Sent as `installer` on the
    /// gRPC route only, and counted toward the bound on both.
    pub installer: Option<String>,
    /// The drift the installer found at this heartbeat; none when it found none. Sent over gRPC
    /// only (`ServiceBeat.drift`): the JSON route is frozen and has no field for it, but the bound
    /// counts it on both, as it counts the installers.
    pub drift: Option<Drift>,
    /// The halt the host holds of the service ([`LocalHalt`]); none while it holds none. Sent
    /// over gRPC only (`ServiceBeat.local_halt`), and counted toward the bound on both, as the
    /// drift is.
    pub local_halt: Option<LocalHalt>,
    /// The observer's reason token for the health; none when it gives none. Sent over gRPC only
    /// (`ServiceBeat.health_reason`), and counted toward the bound on both.
    pub health_reason: Option<String>,
    /// The first bytes of a non-2xx reply of the service's health URL; none when there is none.
    /// Sent over gRPC only (`ServiceBeat.health_body`), counted toward the bound on both, and
    /// dropped with [`ServiceFacts::restarts`] in the first service group of [`DROP_ORDER`].
    pub health_body: Option<String>,
    /// How the service's units have restarted; none where the service manager gives no count. Sent
    /// over gRPC only (`ServiceBeat.restarts`), counted toward the bound on both, and dropped with
    /// [`ServiceFacts::health_body`].
    pub restarts: Option<ServiceRestarts>,
    /// The deferrals of `verify` while the running update waits in its verify window
    /// ([`VerifyDeferrals`]); none otherwise. Sent over gRPC only (`ServiceBeat.step`), counted
    /// toward the bound on both, and dropped with [`ServiceFacts::deferred`]
    /// ([`OptionalFact::DeferralDetail`]).
    pub deferring: Option<VerifyDeferrals>,
}

/// What the host waits for while its update's `verify` defers: the run it is at, how many runs
/// deferred, the last one's reason and detail, and since when. The coordinator shows it in the
/// host's view while the update runs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VerifyDeferrals {
    /// The run of `verify` the update is at, from 1.
    pub attempt: u32,
    /// How many runs of it deferred.
    pub count: u32,
    /// The reason the last of them gave; none when it gave none.
    pub reason: Option<Reason>,
    /// The detail the last of them gave; none when it gave none.
    pub detail: Option<String>,
    /// When the first of them ended, in unix seconds; none when that cannot be told.
    pub since_unix: Option<u64>,
}

impl VerifyDeferrals {
    /// The report of `recorded` at `now`, in unix seconds: the first deferral `age_secs` before
    /// it (at the epoch when the age is greater than `now`).
    pub fn at(recorded: RecordedDeferrals, now: u64) -> VerifyDeferrals {
        VerifyDeferrals {
            attempt: recorded.attempt,
            count: recorded.count,
            reason: recorded.reason,
            detail: recorded.detail,
            since_unix: recorded.age_secs.map(|age| now.saturating_sub(age)),
        }
    }

    /// The report as JSON, with the wire's names: the step `verify`, its run, and the deferrals.
    pub fn to_json(&self) -> Value {
        json!({
            "name": "verify",
            "attempt": self.attempt,
            "deferrals": {
                "count": self.count,
                "reason": self.reason.as_ref().map(Reason::as_str),
                "detail": self.detail,
                "since_unix": self.since_unix,
            },
        })
    }
}

/// A halt the host holds of a service, as the heartbeat reports it: the coordinator shows the
/// host halted with this cause, and tells a generation it has never issued as stale.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LocalHalt {
    /// The halt's reason; none when it has none.
    pub reason: Option<Reason>,
    /// The halt generation the host holds: only a greater one lifts the halt.
    pub generation: u64,
    /// Seconds since that generation was written; none when it is not written, or the time of
    /// the write cannot be read.
    pub age_secs: Option<u64>,
}

impl LocalHalt {
    /// The report of `held` at `now`, in unix seconds; a write stamped after `now` is 0
    /// seconds old.
    pub fn at(held: HeldHalt, now: u64) -> LocalHalt {
        LocalHalt {
            reason: held.reason,
            generation: held.generation,
            age_secs: held.written_unix.map(|written| now.saturating_sub(written)),
        }
    }

    /// The report as JSON, with the wire's names.
    pub fn to_json(&self) -> Value {
        json!({
            "reason": self.reason.as_ref().map(Reason::as_str),
            "generation": self.generation,
            "age_secs": self.age_secs,
        })
    }
}

impl ServiceFacts {
    /// The facts as JSON, with the wire's names.
    pub fn to_json(&self) -> Value {
        let mut facts = json!({
            "name": self.name.as_str(),
            "version": self.version.as_str(),
            "health": self.health.as_str(),
            "updating": self.updating.as_ref().map(Version::as_str),
            "last_update": self.last_update.as_ref().map(OrderResult::to_json),
            "deferred": self.deferred.as_ref().map(DeferredReport::to_json),
            "health_detail": self.health_detail,
            "observed": self.observed.as_ref().map(Observed::to_json),
            "record_try": self.record_try,
            "installer": self.installer,
        });
        if let (Some(drift), Some(map)) = (&self.drift, facts.as_object_mut()) {
            map.insert(
                "drift".to_owned(),
                json!({ "found": drift.found, "recorded": drift.recorded }),
            );
        }
        if let (Some(halt), Some(map)) = (&self.local_halt, facts.as_object_mut()) {
            map.insert("local_halt".to_owned(), halt.to_json());
        }
        // `facts` is an object: indexing it by a new key inserts the key.
        if let Some(reason) = &self.health_reason {
            facts["health_reason"] = reason.clone().into();
        }
        if let Some(body) = &self.health_body {
            facts["health_body"] = body.clone().into();
        }
        if let Some(restarts) = &self.restarts {
            facts["restarts"] = restarts_json(restarts);
        }
        if let Some(deferring) = &self.deferring {
            facts["step"] = deferring.to_json();
        }
        facts
    }
}

/// What the enrollment loop last said of the host's certificate, which every heartbeat reports
/// ([`crate::RenewalSource`]).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Renewal {
    /// The last second the host's current certificate is valid, in seconds since the epoch;
    /// none while the host holds no certificate.
    pub cert_not_after_unix: Option<u64>,
    /// Why the last step of enrollment or renewal failed, at most
    /// [`hostkeeper_wire::wire::MAX_RENEW_ERROR`] bytes; none once a step succeeds.
    pub last_renew_error: Option<String>,
}

/// Why the host's Sigstore trusted root needs attention, as the daemon's report of it says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RootReason {
    /// Older than the daemon's limit.
    Stale,
    /// No file of the root is present.
    Missing,
    /// The file cannot be read, or is not trusted roots.
    Unparseable,
}

impl RootReason {
    /// Its word in a heartbeat's bound: the reason's name in lowercase.
    pub const fn as_str(self) -> &'static str {
        match self {
            RootReason::Stale => "stale",
            RootReason::Missing => "missing",
            RootReason::Unparseable => "unparseable",
        }
    }
}

/// What the daemon's report says of the Sigstore trusted root it checks packages with, which
/// every gRPC heartbeat carries ([`crate::TrustedRootSource`]).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct TrustedRootFacts {
    /// The seconds since the root's file was last written; none when no file is present.
    pub age_secs: Option<u64>,
    /// Why the root needs attention; none when it needs none.
    pub reason: Option<RootReason>,
}

/// One heartbeat.
#[derive(Clone, Debug, PartialEq)]
pub struct Heartbeat {
    pub platform: Platform,
    /// The daemon's own version; its name is [`AGENT_NAME`].
    pub agent_version: Version,
    /// The features announced: [`ANNOUNCED`].
    pub features: Vec<Feature>,
    /// Every service installed on the host, one entry each.
    pub services: Vec<ServiceFacts>,
    /// The host's unix clock when the heartbeat was made, which the coordinator holds against
    /// its own.
    pub sent_unix: u64,
    /// The host's certificate, as the enrollment loop last said it.
    pub renewal: Renewal,
    /// The trusted root, as the daemon reported it when the heartbeat was made; none from a
    /// daemon that keeps no root to report, which the coordinator reads as unknown.
    pub trusted_root: Option<TrustedRootFacts>,
    /// The installers the daemon can run, by name, as given at start, or as the daemon's
    /// [`crate::RepositorySink`] lists them at this heartbeat: sent as `installers`
    /// on the gRPC route only. The JSON route is frozen and sends none, but the bound counts
    /// them on both, as the trusted root is counted.
    pub installers: Vec<String>,
    /// What the daemon's repository configuration holds; none from a daemon that has none to
    /// manage. Sent over gRPC only, and counted toward the bound on both.
    pub repositories: Option<RepositoriesReport>,
    /// The generation of the facts the daemon's facts file holds; none from a daemon that has
    /// no facts file or has written none yet. Sent over gRPC only, and counted toward the bound
    /// on both.
    pub facts_generation: Option<u64>,
    /// The Remote Login probe the daemon ran at its start; none from a daemon that runs none (any
    /// but a Mac's) or has not finished it. Sent over gRPC only, counted toward the bound on both,
    /// and the first optional fact [`fit`] drops.
    pub remote_login_probe: Option<RemoteLoginProbe>,
    /// Whether the Mac's Full Disk Access grant is in force; none from a daemon that reports no
    /// state. Sent over gRPC only, counted toward the bound on both, and never dropped.
    pub full_disk_access: Option<FullDiskAccess>,
    /// What the managed block of the login account's `authorized_keys` holds; none from a daemon
    /// that keeps no operator keys. Sent over gRPC only, and counted toward the bound on both.
    pub operator_keys: Option<KeysReport>,
    /// What the daemon's SSH setup came to; none from a daemon that has none. Sent over gRPC
    /// only, and counted toward the bound on both.
    pub ssh: Option<SshReport>,
    /// What the daemon holds of the host prerequisites and where each stands; none from a daemon
    /// that keeps none. Sent over gRPC only, and counted toward the bound on both.
    pub prerequisites: Option<PrerequisitesReport>,
    /// The host's BMC as the daemon read it; none from a daemon that has read none (a host with no
    /// BMC, a daemon that is not root, a Mac). Sent over gRPC only, and counted toward the bound
    /// on both.
    pub bmc: Option<BmcReport>,
    /// Where the serial console baseline stands on the host; none from a daemon whose config
    /// names no port. Sent over gRPC only, and counted toward the bound on both.
    pub serial_console: Option<SerialConsoleReport>,
    /// What the daemon last found of the host's maintenance (`maintenance-v1`); none from a
    /// daemon that has none, or to a coordinator that does not advertise the feature. Sent over
    /// gRPC only, and counted toward the bound on both.
    pub maintenance: Option<MaintenanceReport>,
    /// The host's hardware health (`host-health-v1`); none from a daemon that reads none, or to a
    /// coordinator that does not advertise the feature. Sent over gRPC only, and counted toward
    /// the bound on both; [`fit`] drops its memory devices, source states and filesystems first,
    /// and gives up its records last.
    pub health: Option<HostHealth>,
}

impl Heartbeat {
    /// The heartbeat as JSON, with the wire's names: what the bound measures. The trusted root
    /// is in it, though the JSON route sends none (`wire_map`).
    pub fn to_json(&self) -> Value {
        let features: Vec<&str> = self.features.iter().map(|f| f.as_str()).collect();
        let services: Vec<Value> = self.services.iter().map(ServiceFacts::to_json).collect();
        let mut beat = Map::new();
        beat.insert("platform".to_owned(), self.platform.as_str().into());
        beat.insert(
            "agent".to_owned(),
            json!({ "name": AGENT_NAME, "version": self.agent_version.as_str() }),
        );
        beat.insert("agent_features".to_owned(), features.into());
        beat.insert("services".to_owned(), services.into());
        beat.insert("sent_unix".to_owned(), self.sent_unix.into());
        if let Some(not_after) = self.renewal.cert_not_after_unix {
            beat.insert("cert_not_after_unix".to_owned(), not_after.into());
        }
        if let Some(error) = &self.renewal.last_renew_error {
            beat.insert("last_renew_error".to_owned(), error.clone().into());
        }
        if let Some(root) = &self.trusted_root {
            if let Some(age) = root.age_secs {
                beat.insert("trusted_root_age_secs".to_owned(), age.into());
            }
            let reason = root.reason.map_or("none", RootReason::as_str);
            beat.insert("trusted_root_reason".to_owned(), reason.into());
        }
        if !self.installers.is_empty() {
            beat.insert("installers".to_owned(), self.installers.clone().into());
        }
        if let Some(report) = &self.repositories {
            let refused = report.refused.as_ref().map(|refusal| {
                json!({
                    "generation": refusal.generation,
                    "digest": refusal.digest,
                    "reason": refusal.reason,
                })
            });
            beat.insert(
                "repositories".to_owned(),
                json!({
                    "generation": report.generation,
                    "digest": report.digest,
                    "refused": refused,
                }),
            );
        }
        if let Some(generation) = self.facts_generation {
            beat.insert("facts_generation".to_owned(), generation.into());
        }
        if let Some(probe) = &self.remote_login_probe {
            beat.insert("remote_login_probe".to_owned(), probe.to_json());
        }
        if let Some(state) = self.full_disk_access {
            beat.insert("full_disk_access".to_owned(), state.as_str().into());
        }
        if let Some(report) = &self.operator_keys {
            let refused = report
                .refused
                .as_ref()
                .map(|refusal| json!({ "digest": refusal.digest, "reason": refusal.reason }));
            beat.insert(
                "operator_keys".to_owned(),
                json!({ "digest": report.digest, "refused": refused, "failed": report.failed }),
            );
        }
        if let Some(report) = &self.ssh {
            beat.insert(
                "ssh".to_owned(),
                json!({
                    "applied_generation": report.applied_generation,
                    "state": report.state,
                    "host_key_fingerprints": report.host_key_fingerprints,
                    "detail": report.detail,
                }),
            );
        }
        if let Some(report) = &self.prerequisites {
            beat.insert("prerequisites".to_owned(), prerequisites_json(report));
        }
        if let Some(report) = &self.bmc {
            beat.insert("bmc".to_owned(), report.to_json());
        }
        if let Some(report) = &self.serial_console {
            beat.insert("serial_console".to_owned(), report.to_json());
        }
        if let Some(report) = &self.maintenance {
            beat.insert("maintenance".to_owned(), maintenance_json(report));
        }
        if let Some(health) = &self.health {
            beat.insert("health".to_owned(), health_json(health));
        }
        Value::Object(beat)
    }

    /// Its size: the bytes of [`Heartbeat::to_json`].
    pub fn encoded_len(&self) -> usize {
        self.to_json().to_string().len()
    }

    /// Whether the heartbeat holds anything of the group `fact`: the groups of the probe, of the
    /// host health's detail, of the services' health bodies and of the updates' log tails are
    /// passed over, not listed, when it holds none; every other group is always dropped and
    /// listed.
    fn holds(&self, fact: OptionalFact) -> bool {
        match fact {
            OptionalFact::RemoteLoginProbe => self.remote_login_probe.is_some(),
            OptionalFact::HostHealthDetail => self.health.as_ref().is_some_and(|health| {
                !health.sources.is_empty()
                    || !health.filesystems.is_empty()
                    || health
                        .baseline
                        .as_ref()
                        .is_some_and(|baseline| !baseline.memory_devices.is_empty())
            }),
            OptionalFact::ServiceHealthBody => self
                .services
                .iter()
                .any(|service| service.health_body.is_some() || service.restarts.is_some()),
            OptionalFact::UpdateLogTail => self.services.iter().any(|service| {
                service
                    .last_update
                    .as_ref()
                    .is_some_and(|result| !result.log_tail.is_empty())
            }),
            OptionalFact::HealthDetail
            | OptionalFact::DeferralDetail
            | OptionalFact::ObserverDetail
            | OptionalFact::HealthRecords => true,
        }
    }

    /// The heartbeat without the group `fact`; for [`OptionalFact::HealthRecords`], without the
    /// last of its host health records.
    fn drop_fact(&mut self, fact: OptionalFact) {
        let services = self.services.iter_mut();
        match fact {
            OptionalFact::RemoteLoginProbe => self.remote_login_probe = None,
            // Each is dropped only from a heartbeat that holds it ([`Heartbeat::holds`], `fit`).
            OptionalFact::HostHealthDetail => self.health.iter_mut().for_each(|health| {
                health.sources.clear();
                health.filesystems.clear();
                health
                    .baseline
                    .iter_mut()
                    .for_each(|baseline| baseline.memory_devices.clear());
            }),
            OptionalFact::HealthRecords => self.health.iter_mut().for_each(|health| {
                health.events.pop();
            }),
            OptionalFact::ServiceHealthBody => services.for_each(|service| {
                service.health_body = None;
                service.restarts = None;
            }),
            OptionalFact::HealthDetail => services.for_each(|service| service.health_detail = None),
            OptionalFact::DeferralDetail => services.for_each(|service| {
                service.deferred = None;
                service.deferring = None;
            }),
            OptionalFact::ObserverDetail => services.for_each(|service| service.observed = None),
            OptionalFact::UpdateLogTail => services.for_each(|service| {
                service
                    .last_update
                    .iter_mut()
                    .for_each(|result| result.log_tail.clear());
            }),
        }
    }
}

/// A group of optional facts a heartbeat loses, every service's at once, to fit its bound.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OptionalFact {
    /// The memory devices of [`Heartbeat::health`]'s baseline, its source states and its
    /// filesystems, the host's own: sent again in a later heartbeat.
    HostHealthDetail,
    /// [`ServiceFacts::health_body`] and [`ServiceFacts::restarts`].
    ServiceHealthBody,
    /// [`Heartbeat::remote_login_probe`], the host's own.
    RemoteLoginProbe,
    /// [`ServiceFacts::health_detail`].
    HealthDetail,
    /// [`ServiceFacts::deferred`] and [`ServiceFacts::deferring`].
    DeferralDetail,
    /// [`ServiceFacts::observed`].
    ObserverDetail,
    /// The `log_tail` of each [`ServiceFacts::last_update`]: the end of the standard error of
    /// the step that decided it. Dropped last of [`DROP_ORDER`], as it says why an update failed.
    UpdateLogTail,
    /// Records of [`Heartbeat::health`], given up one at a time from the last (the least severe,
    /// then the newest, by the order the daemon sends them in) only once every group of
    /// [`DROP_ORDER`] is dropped: they stay with the daemon until a heartbeat carries them and the
    /// coordinator names them written. Listed once, however many were given up. Not in
    /// [`DROP_ORDER`].
    HealthRecords,
}

/// The order in which [`fit`] drops the optional facts.
pub const DROP_ORDER: [OptionalFact; 7] = [
    OptionalFact::HostHealthDetail,
    OptionalFact::ServiceHealthBody,
    OptionalFact::RemoteLoginProbe,
    OptionalFact::HealthDetail,
    OptionalFact::DeferralDetail,
    OptionalFact::ObserverDetail,
    OptionalFact::UpdateLogTail,
];

/// Why a heartbeat is not sent.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Oversize {
    #[error("it lists {count} services, more than {MAX_SERVICES_PER_HEARTBEAT}")]
    Services { count: usize },
    #[error("it is {len} bytes with every optional fact dropped, more than {MAX_HEARTBEAT_BYTES}")]
    Bytes { len: usize },
}

/// A heartbeat within its bound, and the groups of optional facts it lost to get there, in the
/// order they were dropped.
#[derive(Clone, Debug, PartialEq)]
pub struct Fitted {
    pub beat: Heartbeat,
    pub dropped: Vec<OptionalFact>,
}

/// `beat` within its bound: as it is, or without its optional facts, dropped a group at a time
/// in the order of [`DROP_ORDER`] until it fits, then with fewer host health records
/// ([`OptionalFact::HealthRecords`]). The groups of the probe, of the host health's detail, of
/// the services' health bodies and of the updates' log tails are dropped, and listed, only when
/// the heartbeat holds something of them.
///
/// # Errors
/// More services than [`MAX_SERVICES_PER_HEARTBEAT`], or more than [`MAX_HEARTBEAT_BYTES`] with
/// every optional fact dropped.
pub fn fit(mut beat: Heartbeat) -> Result<Fitted, Oversize> {
    let count = beat.services.len();
    if count > MAX_SERVICES_PER_HEARTBEAT {
        return Err(Oversize::Services { count });
    }
    let mut dropped = Vec::new();
    for fact in DROP_ORDER {
        if beat.encoded_len() <= MAX_HEARTBEAT_BYTES {
            return Ok(Fitted { beat, dropped });
        }
        // A heartbeat that holds nothing of the group has none to lose: it is passed over, not
        // listed.
        if !beat.holds(fact) {
            continue;
        }
        beat.drop_fact(fact);
        dropped.push(fact);
    }
    // Then the host health records, one at a time from the last, listed once.
    while beat.encoded_len() > MAX_HEARTBEAT_BYTES
        && beat
            .health
            .as_ref()
            .is_some_and(|health| !health.events.is_empty())
    {
        beat.drop_fact(OptionalFact::HealthRecords);
        if !dropped.contains(&OptionalFact::HealthRecords) {
            dropped.push(OptionalFact::HealthRecords);
        }
    }
    let len = beat.encoded_len();
    if len <= MAX_HEARTBEAT_BYTES {
        Ok(Fitted { beat, dropped })
    } else {
        Err(Oversize::Bytes { len })
    }
}

/// The host prerequisites report as the heartbeat's JSON counts it: the field names of the gRPC
/// message, the status by its wire name.
fn prerequisites_json(report: &PrerequisitesReport) -> Value {
    let refused = report
        .refused
        .as_ref()
        .map(|refusal| json!({ "digest": refusal.digest, "reason": refusal.reason }));
    let states: Vec<Value> = report
        .states
        .iter()
        .map(|state| {
            json!({
                "name": state.name,
                "status": state.status.as_str(),
                "version": state.version,
                "reason": state.reason,
                "failures": state.failures,
                "next_try_unix": state.next_try_unix,
                "seen_unix": state.seen_unix,
            })
        })
        .collect();
    json!({ "digest": report.digest, "refused": refused, "states": states })
}
