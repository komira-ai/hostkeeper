//! The loop's [`Heartbeat`] as the `HeartbeatRequest` of `hostkeeper.agent.v1`, and the
//! `HeartbeatResponse` as the loop's [`Reply`]: every conversion between the two families of
//! types, in one place, for [`crate::GrpcMtlsLink`]. It keeps the semantics of `wire_map`, which
//! does the same for the JSON route.
//!
//! **Out.** The request names the platform and the agent (`hostkeeper` and its version),
//! announces the features, and lists every installed service, which is sent even when there is
//! none. Of a service, the name, version, health, running update, verdict and deferral go out;
//! the installer goes out as `installer` when there is one; the repositories report goes out as `repositories`; the observer's detail and the health
//! detail have no field and do not. A drift goes out as `drift`; one whose string is outside a
//! package version's grammar is left out, and the beat is sent without it. Of a verdict, the
//! target, outcome, phase, class, reason, order id and try go out, and so do the forced flag and
//! the detail, which this message has fields for. A deferred verdict has no outcome here: the
//! service's `deferred` report says it, so its `last_update` is left out. A service name or a
//! version outside the wire's grammars cannot be sent, and the heartbeat is refused by name
//! ([`Unsendable`]), never sent without it. The daemon's trusted root goes out as its age and
//! reason (`TRUSTED_ROOT_REASON_NONE` for a root that needs no attention); a heartbeat with no
//! report of the root leaves the age out and the reason unspecified, which the coordinator reads
//! as unknown. The JSON route has no field for it. The installers go out as `installers`, and the
//! JSON route has no field for them either, nor for a service's installer. The generation of the
//! facts the daemon's facts file holds goes out as `facts_generation` when there is one; the
//! JSON route has no field for it. The report of the daemon's sshd setup goes out as `ssh` when
//! there is one; the JSON route has no field for it either. The state of the Mac's Full Disk
//! Access grant goes out as `full_disk_access`, unspecified when the daemon reports none; the JSON
//! route has no field for it.
//!
//! **In.** The advertised features the daemon knows, and the halt clear generations of the
//! services the daemon could run (a name outside its grammar names none), in the order of the
//! service names. The `acks` are the verdicts the coordinator stored, each kept when the
//! daemon's grammars read its service name and order id and dropped otherwise. An order is the loop's
//! when its verb is `update`, `force`, `install`, `uninstall`, `abort` or `clear_record` and the
//! daemon's grammars read every word of it. The `repositories` set is kept as decoded, with no check of it: the daemon judges it. An `update`, `force` or `install` carries the `target`
//! entry as decoded (see [`Entry`]), with no check of it: the daemon judges it. Any other order (a verb the daemon does not run, no verb, or a word the
//! daemon cannot read) is not run: it is returned beside the reply ([`Mapped::dropped`]), with
//! why, for the link to log. The `facts` are kept as decoded, their labels by key, with no check
//! of them: the daemon writes them.

use hostkeeper_config::names::{ServiceName, Version};
use hostkeeper_hook::{Class, Phase};
use hostkeeper_proto::hostkeeper::agent::v1 as pb;
use hostkeeper_wire::version::Version as WireVersion;
use hostkeeper_wire::wire::{is_drift_version, is_service_name};

use crate::beat::{
    AGENT_NAME, Feature, Health, Heartbeat, LocalHalt, Platform, RootReason, ServiceFacts,
    VerifyDeferrals,
};
use crate::full_disk_access::FullDiskAccess;
use crate::host_facts::PushedFacts;
use crate::host_ssh::{PushedSsh, SshReport};
use crate::names::{OrderId, PackageDigest};
use crate::operator_keys::{KeysReport, PushedKeys};
use crate::order::{
    DeferredReport, Entry, MaintainOrder, Order, OrderResult, Outcome, Reply, Target, Verb,
};
use crate::ports::{Drift, Unsendable};
use crate::prerequisites::{
    PrerequisiteState, PrerequisiteStatus, PrerequisitesReport, PushedPrerequisites,
};
use crate::probe::RemoteLoginProbe;
use crate::repositories::{PushedSet, RepositoriesReport};
use crate::wire_map::acknowledged;

/// Why an order whose verb the daemon does not run, or that has none, is not run.
pub(crate) const NOT_RUN: &str = "the daemon runs only update, force, install, uninstall, abort, clear_record and maintain orders";
/// Why an order whose words the daemon's grammars refuse is not run.
pub(crate) const NOT_READ: &str =
    "its service, version, order id or digest is not one the daemon reads";

/// The heartbeat `beat` as the protobuf request.
pub(crate) fn heartbeat(beat: &Heartbeat) -> Result<pb::HeartbeatRequest, Unsendable> {
    let agent_version = version(&beat.agent_version)?;
    let services = beat
        .services
        .iter()
        .map(service)
        .collect::<Result<Vec<pb::ServiceBeat>, Unsendable>>()?;
    Ok(pb::HeartbeatRequest {
        ssh: beat.ssh.as_ref().map(ssh_report),
        installers: beat.installers.clone(),
        platform: platform(beat.platform).into(),
        agent: Some(pb::AgentInfo {
            name: AGENT_NAME.to_owned(),
            version: agent_version,
        }),
        features: beat
            .features
            .iter()
            .map(|f| f.as_str().to_owned())
            .collect(),
        services,
        sent_unix: Some(beat.sent_unix),
        cert_not_after_unix: beat.renewal.cert_not_after_unix,
        last_renew_error: beat.renewal.last_renew_error.clone(),
        repositories: beat.repositories.as_ref().map(repositories_report),
        trusted_root_age_secs: beat.trusted_root.and_then(|root| root.age_secs),
        trusted_root_reason: beat
            .trusted_root
            .map_or(pb::TrustedRootReason::Unspecified, |root| {
                root.reason.map_or(pb::TrustedRootReason::None, root_reason)
            })
            .into(),
        facts_generation: beat.facts_generation,
        remote_login_probe: beat.remote_login_probe.as_ref().map(remote_login_probe),
        full_disk_access: beat
            .full_disk_access
            .map_or(pb::FullDiskAccess::Unspecified, access)
            .into(),
        operator_keys: beat.operator_keys.as_ref().map(keys_report),
        prerequisites: beat.prerequisites.as_ref().map(prerequisites_report),
        bmc: beat.bmc.as_ref().map(|report| pb::BmcReport {
            ip: report.ip.clone(),
            mac: report.mac.clone(),
        }),
        serial_console: beat
            .serial_console
            .as_ref()
            .map(|report| pb::SerialConsoleReport {
                port: report.port.clone(),
                state: report.state.clone(),
                detail: report.detail.clone(),
            }),
        maintenance: beat.maintenance.clone(),
        health: beat.health.clone(),
    })
}

/// The Remote Login probe as `remote_login_probe`.
fn remote_login_probe(probe: &RemoteLoginProbe) -> pb::RemoteLoginProbe {
    pb::RemoteLoginProbe {
        started_unix: probe.started_unix,
        steps: probe
            .steps
            .iter()
            .map(|step| pb::ProbeStep {
                name: step.name.clone(),
                argv: step.argv.clone(),
                exit_code: step.exit_code,
                stdout: step.stdout.clone(),
                stderr: step.stderr.clone(),
                error: step.error.clone(),
                truncated: step.truncated,
            })
            .collect(),
    }
}

/// The SSH report as `ssh`.
fn ssh_report(report: &SshReport) -> pb::SshReport {
    pb::SshReport {
        applied_generation: report.applied_generation,
        state: report.state.clone(),
        host_key_fingerprints: report.host_key_fingerprints.clone(),
        detail: report.detail.clone(),
    }
}

/// The SSH access of an answer.
fn pushed_ssh(access: pb::SshAccess) -> PushedSsh {
    let pb::SshAccess {
        generation,
        enabled,
        ca_public_keys,
        login_user,
        principal,
        revoked_serials,
        password_auth,
    } = access;
    PushedSsh {
        generation,
        enabled,
        ca_public_keys,
        login_user,
        principal,
        revoked_serials,
        password_auth,
    }
}

/// The repositories report as `repositories`.
fn repositories_report(report: &RepositoriesReport) -> pb::RepositoriesReport {
    pb::RepositoriesReport {
        generation: report.generation,
        digest: report.digest.clone(),
        refused: report
            .refused
            .as_ref()
            .map(|refusal| pb::RepositoryRefusal {
                generation: refusal.generation,
                digest: refusal.digest.clone(),
                reason: refusal.reason.clone(),
            }),
    }
}

/// The report of the operator keys as `operator_keys`.
fn keys_report(report: &KeysReport) -> pb::OperatorKeysReport {
    pb::OperatorKeysReport {
        digest: report.digest.clone(),
        refused: report
            .refused
            .as_ref()
            .map(|refusal| pb::OperatorKeysRefusal {
                digest: refusal.digest.clone(),
                reason: refusal.reason.clone(),
            }),
        failed: report.failed.clone(),
    }
}

/// The report of the host prerequisites as `prerequisites`.
fn prerequisites_report(report: &PrerequisitesReport) -> pb::PrerequisitesReport {
    pb::PrerequisitesReport {
        digest: report.digest.clone(),
        refused: report
            .refused
            .as_ref()
            .map(|refusal| pb::PrerequisitesRefusal {
                digest: refusal.digest.clone(),
                reason: refusal.reason.clone(),
            }),
        states: report.states.iter().map(prerequisite_state).collect(),
    }
}

/// One prerequisite's state as a `PrerequisiteState`.
fn prerequisite_state(state: &PrerequisiteState) -> pb::PrerequisiteState {
    let status = match state.status {
        PrerequisiteStatus::Pending => pb::PrerequisiteStatus::Pending,
        PrerequisiteStatus::Present => pb::PrerequisiteStatus::Present,
        PrerequisiteStatus::Installing => pb::PrerequisiteStatus::Installing,
        PrerequisiteStatus::Failed => pb::PrerequisiteStatus::Failed,
        PrerequisiteStatus::NotApplicable => pb::PrerequisiteStatus::NotApplicable,
        PrerequisiteStatus::Unknown => pb::PrerequisiteStatus::Unknown,
    };
    pb::PrerequisiteState {
        name: state.name.clone(),
        status: status.into(),
        version: state.version.clone(),
        reason: state.reason.clone(),
        failures: state.failures,
        next_try_unix: state.next_try_unix,
        seen_unix: state.seen_unix,
    }
}

/// A Full Disk Access state.
fn access(state: FullDiskAccess) -> pb::FullDiskAccess {
    match state {
        FullDiskAccess::Granted => pb::FullDiskAccess::Granted,
        FullDiskAccess::NotGranted => pb::FullDiskAccess::NotGranted,
        FullDiskAccess::NotApplicable => pb::FullDiskAccess::NotApplicable,
        FullDiskAccess::Undetermined => pb::FullDiskAccess::Undetermined,
    }
}

/// A trusted root's reason.
fn root_reason(reason: RootReason) -> pb::TrustedRootReason {
    match reason {
        RootReason::Stale => pb::TrustedRootReason::Stale,
        RootReason::Missing => pb::TrustedRootReason::Missing,
        RootReason::Unparseable => pb::TrustedRootReason::Unparseable,
    }
}

/// One installed service.
fn service(facts: &ServiceFacts) -> Result<pb::ServiceBeat, Unsendable> {
    let name = facts.name.as_str();
    if !is_service_name(name) {
        return Err(Unsendable::ServiceName(name.to_owned()));
    }
    let last_update = match &facts.last_update {
        Some(result) => verdict(result)?,
        None => None,
    };
    let deferred = facts.deferred.as_ref().map(deferral).transpose()?;
    Ok(pb::ServiceBeat {
        name: name.to_owned(),
        version: version(&facts.version)?,
        health: health(facts.health).into(),
        last_update,
        updating: facts.updating.as_ref().map(version).transpose()?,
        deferred,
        record_try: facts.record_try,
        installer: facts.installer.clone(),
        drift: facts.drift.as_ref().and_then(drift),
        local_halt: facts.local_halt.as_ref().map(local_halt),
        health_reason: facts.health_reason.clone(),
        health_body: facts.health_body.clone(),
        restarts: facts.restarts.clone(),
        step: facts.deferring.as_ref().map(deferring),
        ..pb::ServiceBeat::default()
    })
}

/// The deferrals of a running `verify` as `step`: the step `verify`, its run, and `deferrals`.
fn deferring(deferring: &VerifyDeferrals) -> pb::StepRun {
    pb::StepRun {
        name: "verify".to_owned(),
        attempt: deferring.attempt,
        deferrals: Some(pb::StepDeferrals {
            count: deferring.count,
            reason: deferring
                .reason
                .as_ref()
                .map(|reason| reason.as_str().to_owned()),
            detail: deferring.detail.clone(),
            since_unix: deferring.since_unix,
        }),
    }
}

/// A halt the host holds as `local_halt`.
fn local_halt(halt: &LocalHalt) -> pb::LocalHalt {
    pb::LocalHalt {
        reason: halt
            .reason
            .as_ref()
            .map(|reason| reason.as_str().to_owned()),
        generation: halt.generation,
        age_secs: halt.age_secs,
    }
}

/// A drift as `drift`; none for one whose string is outside the grammar of a package version,
/// which is dropped as the beat drops its other optional facts, never refusing the heartbeat.
fn drift(drift: &Drift) -> Option<pb::DriftReport> {
    let good = |text: &Option<String>| text.as_deref().is_none_or(is_drift_version);
    (good(&drift.found) && good(&drift.recorded)).then(|| pb::DriftReport {
        found: drift.found.clone(),
        recorded: drift.recorded.clone(),
    })
}

/// A verdict as `last_update`: none for a deferral, which `deferred` says.
fn verdict(result: &OrderResult) -> Result<Option<pb::UpdateResult>, Unsendable> {
    let outcome = match result.outcome {
        Outcome::Succeeded => pb::Outcome::Succeeded,
        Outcome::Failed => pb::Outcome::Failed,
        Outcome::Deferred { .. } => return Ok(None),
    };
    Ok(Some(pb::UpdateResult {
        target: version(&result.target)?,
        outcome: outcome.into(),
        phase: result
            .phase
            .map_or(pb::FailurePhase::Unspecified, phase)
            .into(),
        class: result
            .class
            .map_or(pb::FailureClass::Unspecified, class)
            .into(),
        reason: result
            .reason
            .as_ref()
            .map(|reason| reason.as_str().to_owned())
            .unwrap_or_default(),
        order_try: Some(result.order.order_try),
        order_id: Some(result.order.id.as_str().to_owned()),
        forced: result.forced,
        detail: result.detail.clone(),
        log_tail: result.log_tail.clone(),
        ..pb::UpdateResult::default()
    }))
}

/// A deferral while its retry time is ahead.
fn deferral(report: &DeferredReport) -> Result<pb::DeferredReport, Unsendable> {
    Ok(pb::DeferredReport {
        target: version(&report.target)?,
        reason: report.reason.as_str().to_owned(),
        retry_after_secs: report.retry_after_secs,
    })
}

/// A version in the wire's grammar, which is narrower than the daemon's.
fn version(version: &Version) -> Result<String, Unsendable> {
    WireVersion::parse(version.as_str())
        .map(|_| version.as_str().to_owned())
        .map_err(|_| Unsendable::Version(version.as_str().to_owned()))
}

fn platform(platform: Platform) -> pb::Platform {
    match platform {
        Platform::LinuxX86_64 => pb::Platform::LinuxX8664,
        Platform::LinuxArm64 => pb::Platform::LinuxArm64,
        Platform::DarwinArm64 => pb::Platform::DarwinArm64,
    }
}

fn health(health: Health) -> pb::Health {
    match health {
        Health::Healthy => pb::Health::Healthy,
        Health::Unhealthy => pb::Health::Unhealthy,
        Health::Absent => pb::Health::Absent,
    }
}

fn phase(phase: Phase) -> pb::FailurePhase {
    match phase {
        Phase::BeforeCommit => pb::FailurePhase::BeforeCommit,
        Phase::GateRelease => pb::FailurePhase::GateRelease,
        Phase::GateEnvironment => pb::FailurePhase::GateEnvironment,
        Phase::AfterCommit => pb::FailurePhase::AfterCommit,
        Phase::Halt => pb::FailurePhase::Halt,
    }
}

fn class(class: Class) -> pb::FailureClass {
    match class {
        Class::Release => pb::FailureClass::Release,
        Class::Environment => pb::FailureClass::Environment,
    }
}

/// An order of the response that the loop is not given, and why.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Dropped {
    /// What it is, for the log: the verb and the order id.
    pub what: String,
    pub why: &'static str,
}

/// The loop's reply of a response, and the order of the response the loop is not given.
pub(crate) struct Mapped {
    pub reply: Reply,
    pub dropped: Option<Dropped>,
}

/// The response as the loop's reply.
pub(crate) fn reply(response: pb::HeartbeatResponse) -> Mapped {
    let pb::HeartbeatResponse {
        order,
        features,
        halt_generations,
        acks,
        repositories,
        facts,
        operator_keys,
        ssh,
        prerequisites,
        health_written,
    } = response;
    let features = features
        .iter()
        .filter_map(|name| Feature::parse(name))
        .collect();
    let mut halts: Vec<(String, u64)> = halt_generations.into_iter().collect();
    halts.sort();
    let halt_generations = halts
        .into_iter()
        .filter_map(|(name, generation)| {
            ServiceName::new(&name)
                .ok()
                .map(|service| (service, generation))
        })
        .collect();
    let acknowledged = acks
        .iter()
        .filter_map(|ack| acknowledged(&ack.service, &ack.order_id, ack.order_try))
        .collect();
    let (order, maintain, dropped) = match order {
        Some(pb::Order {
            order_id,
            r#try: order_try,
            verb: Some(pb::order::Verb::Maintain(maintain)),
        }) => match OrderId::new(&order_id) {
            Ok(id) => {
                let order = MaintainOrder {
                    id,
                    order_try,
                    maintain,
                };
                (None, Some(order), None)
            }
            Err(_) => {
                let dropped = Dropped {
                    what: format!("maintain order {order_id:?}"),
                    why: NOT_READ,
                };
                (None, None, Some(dropped))
            }
        },
        Some(order) => {
            let (order, dropped) = order_of(order);
            (order, None, dropped)
        }
        None => (None, None, None),
    };
    Mapped {
        reply: Reply {
            order,
            features,
            halt_generations,
            acknowledged,
            repositories: repositories.map(|set| PushedSet {
                generation: set.generation,
                digest: set.digest,
                entries: set.entries,
            }),
            facts: facts.map(|facts| PushedFacts {
                generation: facts.generation,
                host_id: facts.host_id,
                host_group: facts.host_group,
                labels: facts.labels.into_iter().collect(),
            }),
            operator_keys: operator_keys.map(|set| PushedKeys {
                digest: set.digest,
                keys: set.keys,
            }),
            ssh: ssh.map(pushed_ssh),
            prerequisites: prerequisites.map(|set| PushedPrerequisites {
                digest: set.digest,
                names: set.names,
            }),
            maintain,
            health_written,
        },
        dropped,
    }
}

/// The words of a protobuf order that names a package: service, version, package digest and
/// index digest (empty: none).
struct TargetTerms {
    service: String,
    version: String,
    digest: String,
    index_digest: String,
    /// The entry the coordinator picked, as decoded; none when the order names none.
    entry: Option<Entry>,
}

/// What a protobuf verb names: a version and package, or the service alone.
enum Terms {
    Target(fn(Target) -> Verb, Box<TargetTerms>),
    Service(fn(ServiceName) -> Verb, String),
}

/// The loop's order of the protobuf order, or why it is not run.
fn order_of(order: pb::Order) -> (Option<Order>, Option<Dropped>) {
    let pb::Order {
        order_id,
        r#try: order_try,
        verb,
    } = order;
    let (name, terms) = match verb {
        Some(pb::order::Verb::Update(a)) => (
            "update",
            Terms::Target(
                Verb::Update,
                Box::new(TargetTerms {
                    service: a.service,
                    version: a.version,
                    digest: a.package_digest,
                    index_digest: a.index_digest,
                    entry: a.target.map(Entry::new),
                }),
            ),
        ),
        Some(pb::order::Verb::ForceRollback(a)) => (
            "force_rollback",
            Terms::Target(
                Verb::ForceRollback,
                Box::new(TargetTerms {
                    service: a.service,
                    version: a.version,
                    digest: a.package_digest,
                    index_digest: a.index_digest,
                    entry: a.target.map(Entry::new),
                }),
            ),
        ),
        Some(pb::order::Verb::Force(a)) => (
            "force",
            Terms::Target(
                Verb::Force,
                Box::new(TargetTerms {
                    service: a.service,
                    version: a.version,
                    digest: a.package_digest,
                    index_digest: a.index_digest,
                    entry: a.target.map(Entry::new),
                }),
            ),
        ),
        Some(pb::order::Verb::Install(a)) => (
            "install",
            Terms::Target(
                Verb::Install,
                Box::new(TargetTerms {
                    service: a.service,
                    version: a.version,
                    digest: a.package_digest,
                    index_digest: a.index_digest,
                    entry: a.target.map(Entry::new),
                }),
            ),
        ),
        Some(pb::order::Verb::Uninstall(a)) => {
            ("uninstall", Terms::Service(Verb::Uninstall, a.service))
        }
        Some(pb::order::Verb::Abort(a)) => ("abort", Terms::Service(Verb::Abort, a.service)),
        Some(pb::order::Verb::ClearRecord(a)) => {
            ("clear_record", Terms::Service(Verb::ClearRecord, a.service))
        }
        _ => {
            let dropped = Dropped {
                what: format!("order {order_id:?}"),
                why: NOT_RUN,
            };
            return (None, Some(dropped));
        }
    };
    let verb = match terms {
        Terms::Target(verb, terms) => target(&terms).map(verb),
        Terms::Service(verb, service) => ServiceName::new(&service).ok().map(verb),
    };
    match (verb, OrderId::new(&order_id)) {
        (Some(verb), Ok(id)) => {
            let order = Order {
                id,
                order_try,
                verb,
            };
            (Some(order), None)
        }
        _ => {
            let dropped = Dropped {
                what: format!("{name} order {order_id:?}"),
                why: NOT_READ,
            };
            (None, Some(dropped))
        }
    }
}

/// What an order acts on, when the daemon's grammars read the service, version and digests. An
/// empty index digest is none; a non-empty one the grammar refuses makes the order unreadable.
fn target(terms: &TargetTerms) -> Option<Target> {
    let index_digest = if terms.index_digest.is_empty() {
        None
    } else {
        Some(PackageDigest::new(&terms.index_digest).ok()?)
    };
    Some(Target {
        service: ServiceName::new(&terms.service).ok()?,
        version: Version::new(&terms.version).ok()?,
        digest: PackageDigest::new(&terms.digest).ok()?,
        index_digest,
        entry: terms.entry.clone(),
    })
}

#[cfg(test)]
#[path = "proto_map_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "proto_map_facts_tests.rs"]
mod facts_tests;

#[cfg(test)]
#[path = "proto_map_keys_tests.rs"]
mod keys_tests;

#[cfg(test)]
#[path = "proto_map_prerequisites_tests.rs"]
mod prerequisites_tests;

#[cfg(test)]
#[path = "proto_map_local_halt_tests.rs"]
mod local_halt_tests;

#[cfg(test)]
#[path = "proto_map_bmc_tests.rs"]
mod bmc_tests;

#[cfg(test)]
#[path = "proto_map_serial_console_tests.rs"]
mod serial_console_tests;

#[cfg(test)]
#[path = "proto_map_maintenance_tests.rs"]
mod maintenance_tests;

#[cfg(test)]
#[path = "proto_map_health_tests.rs"]
mod health_tests;

#[cfg(test)]
#[path = "proto_map_deferring_tests.rs"]
mod deferring_tests;
