//! The typed orders a heartbeat answer carries on a transport that carries them: the
//! operator's, which go instead of the rollout gate's update (an `abort` an operator queued,
//! `Hosts.Abort`, a `clear_record` one queued, `Hosts.ClearRecord` ([`crate::clear_record`]),
//! the coordinator's own forces ([`crate::auto_force`]),
//! and the `force` of a standing force, [`crate::force`]); the gate's update
//! itself, with the terms the JSON answer carries ([`Order::Update`]); the gate's own
//! `install` and `uninstall` ([`crate::decide`]); and a maintenance run's `maintain`
//! ([`crate::decide_maintenance`]).
//!
//! They go only over a transport that carries typed orders
//! ([`crate::service::Coordinator::heartbeat_with_orders`], the `Order` of
//! `hostkeeper.agent.v1`), and only to a daemon that announced the order's feature: [`ABORT_FEATURE`]
//! for an abort, [`crate::clear_record::FEATURE`] for a clear-record, [`crate::force::FEATURE`]
//! for a force (the coordinator's own among them), [`INSTALL_FEATURE`] for an install or an
//! uninstall, [`crate::maintenance::FEATURE`] for a `maintain`. The gate's update to a version
//! below the one the host runs goes as a `force_rollback` ([`Order::ForceRollback`]) to a daemon
//! that announced [`crate::force_rollback::FEATURE`], and as an `update` to any other. The JSON
//! heartbeat route carries none of the operator's orders, an install or an uninstall, so its answers never name
//! them, and an abort or a clear-record queued for a host that cannot be sent it waits. An
//! abort, a clear-record and a force take no update slot; an install and an uninstall take it as
//! an update does.
//!
//! An abort and a clear-record are each sent once: taken from the queue when answered. A force's order goes
//! to each host the force orders at every heartbeat until the host runs the version and is settled
//! there (its service not absent, its last update no failure to the version), is running the
//! force (it reports updating to the version) or reported a verdict of the force's order id; so a
//! lost answer is sent again, a host that reported the force failed is not ordered again, and a
//! host left on the version by an earlier force that failed is ordered a new force of it. A pair an operator held after the force was ordered is not sent it, unless the force
//! included held pairs.

use std::sync::Arc;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::release::v1::Target;
use hostkeeper_wire::HostId;
use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::PackageDigest;
use prost::Message as _;

use crate::fleet::Fleet;
use crate::force::ForceRecord;
use crate::ops::OpsState;
use crate::registry::Digest;
use crate::services::Services;

/// The feature a daemon announces to be sent an `abort`.
pub const ABORT_FEATURE: &str = "abort-v1";

/// The feature a daemon announces to be sent an `install` and an `uninstall`.
pub const INSTALL_FEATURE: &str = "install-v1";

/// How many hex digits of the package digest an install's order id carries: `install-` and
/// these fit the 64 bytes of an order id.
const INSTALL_ID_DIGITS: usize = 24;

/// The order id of an install of the package `digest`: `install-` and the first
/// [`INSTALL_ID_DIGITS`] digits of the digest, so every release has its own.
#[must_use]
pub fn install_order_id(digest: &Digest) -> String {
    let digits = digest
        .as_str()
        .get(..INSTALL_ID_DIGITS)
        .unwrap_or(digest.as_str());
    format!("install-{digits}")
}

/// The `index_digest` of an order as the agent's messages say it: the digest, or empty when the
/// order names no index (the daemon checks none).
fn index_text(digest: Option<&Digest>) -> String {
    digest.map(ToString::to_string).unwrap_or_default()
}

/// The entry of a release picked for a host ([`crate::picks`]), as an order carries it to a daemon
/// that announced [`crate::picks::TARGET_FEATURE`]. Two are equal when they encode to the same
/// bytes.
#[derive(Clone, Debug)]
pub struct PickedTarget(Arc<Target>);

impl PickedTarget {
    /// The entry `target`.
    #[must_use]
    pub fn new(target: Target) -> Self {
        Self(Arc::new(target))
    }

    /// The entry.
    #[must_use]
    pub fn target(&self) -> &Target {
        &self.0
    }
}

impl PartialEq for PickedTarget {
    fn eq(&self, other: &Self) -> bool {
        self.0.encode_to_vec() == other.0.encode_to_vec()
    }
}

impl Eq for PickedTarget {}

/// The entry as the agent's messages carry it.
fn target_of(target: Option<&PickedTarget>) -> Option<Target> {
    target.map(|picked| picked.target().clone())
}

/// An order a heartbeat answer carries as a typed order: an operator's, or the rollout gate's
/// update with its terms, install or uninstall.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Order {
    /// The rollout gate's update, with the terms the answer of an `order-v1` agent carries too
    /// ([`crate::order_terms`]): the same order id, try and package digest. The JSON route
    /// carries no order.
    Update {
        /// The service.
        service: String,
        /// The version to run.
        version: Version,
        /// The package digest of the entry picked for the host.
        digest: PackageDigest,
        /// The digest of the release index set beside the targets; none for a set with none.
        index_digest: Option<Digest>,
        /// The order's id ([`crate::order_terms::order_id_text`]).
        order_id: String,
        /// The try ([`Fleet::next_try`]).
        order_try: u64,
        /// The entry of the release picked for the host, for a version set with targets and a
        /// daemon that announced [`crate::picks::TARGET_FEATURE`]; its digest is `digest`.
        target: Option<PickedTarget>,
    },
    /// The rollout gate's update to a version below the one the host runs, as a daemon that
    /// announced [`crate::force_rollback::FEATURE`] is sent it ([`crate::force_rollback`]): the
    /// hooked update that the daemon does not refuse `below_running`. Its terms are the update's.
    ForceRollback {
        /// The service.
        service: String,
        /// The version to run, below the one the host runs.
        version: Version,
        /// The package digest of the entry picked for the host.
        digest: PackageDigest,
        /// The digest of the release index set beside the targets; none for a set with none.
        index_digest: Option<Digest>,
        /// The order's id: the update's ([`crate::order_terms::order_id_text`]).
        order_id: String,
        /// The try ([`Fleet::next_try`]).
        order_try: u64,
        /// The entry of the release picked for the host, for a version set with targets and a
        /// daemon that announced [`crate::picks::TARGET_FEATURE`]; its digest is `digest`.
        target: Option<PickedTarget>,
    },
    /// Stop the service's running step and end its order in the halt phase.
    Abort {
        /// The service.
        service: String,
        /// The order's id: `abort-<n>`, the number of its audit entry.
        order_id: String,
    },
    /// Set aside the service's step record when it does not read.
    ClearRecord {
        /// The service.
        service: String,
        /// The order's id: `clear-record-<n>`, the number of its audit entry
        /// ([`crate::clear_record::order_id`]).
        order_id: String,
    },
    /// No step of an update: stop the service's units, switch to the version, link, run the
    /// target's boot step, start them, report.
    Force {
        /// The service.
        service: String,
        /// The version forced.
        version: Version,
        /// The package digest of the entry picked for the host.
        digest: Digest,
        /// The digest of the release index set beside the targets; none for a set with none.
        index_digest: Option<Digest>,
        /// Greater than the halt generation the host holds the service under.
        halt_generation: u64,
        /// The force's order id: `force-<generation>`.
        order_id: String,
        /// The try ([`Fleet::next_try`]).
        order_try: u64,
        /// The entry of the release picked for the host, for a version set with targets and a
        /// daemon that announced [`crate::picks::TARGET_FEATURE`]; its digest is `digest`.
        target: Option<PickedTarget>,
    },
    /// Add a service the coordinator assigned to the host, by the update path with no previous
    /// version.
    Install {
        /// The service.
        service: String,
        /// Its desired version.
        version: Version,
        /// The package digest of the entry picked for the host.
        digest: Digest,
        /// The digest of the release index set beside the targets; none for a set with none.
        index_digest: Option<Digest>,
        /// The order's id ([`install_order_id`]).
        order_id: String,
        /// The try ([`Fleet::next_try`]).
        order_try: u64,
        /// The entry of the release picked for the host, for a version set with targets and a
        /// daemon that announced [`crate::picks::TARGET_FEATURE`]; its digest is `digest`.
        target: Option<PickedTarget>,
    },
    /// Stop the service's units, run its `uninstall` hook and remove its package and placed
    /// paths.
    Uninstall {
        /// The service.
        service: String,
        /// The order's id: `uninstall-<generation>` ([`crate::assignment`]).
        order_id: String,
        /// The try ([`Fleet::next_try`]).
        order_try: u64,
    },
    /// Start, retry or put back the host's turn of a maintenance run
    /// ([`crate::decide_maintenance`]).
    Maintain {
        /// What the turn applies, and how.
        maintain: Maintain,
        /// The order's id: `maintain-<run id>`, then `-<n>` for a turn offered again
        /// ([`crate::maintenance_runs::RunHost::order_id`]).
        order_id: String,
        /// The try: 1 for the `RUN` that starts the turn, which a resend of the order keeps; a
        /// new try for each operator's `RETRY` or `PUT_BACK` of the halted turn
        /// ([`crate::maintenance_runs::RunHost::order_try`]).
        order_try: u64,
    },
}

/// The arguments of a `maintain` of a host's turn, as [`crate::decide_maintenance`] made them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Maintain {
    /// The run's id.
    pub run_id: String,
    /// What to do with the turn: `RUN` starts it; `RETRY` and `PUT_BACK` act on it once it
    /// halted, as an operator asked.
    pub action: agent::MaintainAction,
    /// The kinds the turn applies, as the run holds them for the host.
    pub kinds: Vec<agent::MaintenanceKind>,
    /// Which Linux updates a `linux` kind applies: the group's `linux_scope`.
    pub linux_scope: agent::LinuxScope,
    /// How long the drain may take; none: no deadline.
    pub drain_deadline_secs: Option<u64>,
    /// How a `macos` kind is applied: `install`, the one path built.
    pub macos_path: agent::MacosPath,
    /// For `macos`: whether a major upgrade may be staged and installed: the group's
    /// `macos_major`.
    pub macos_major: bool,
    /// How long the host may be silent while it reboots: the group's `return_secs` for the
    /// host's platform.
    pub return_secs: u64,
    /// For `xcode`: the Xcodes of the coordinator's store the host is to have, the versions to
    /// remove and the default ([`crate::maintenance_xcode`]); none when the host's group keeps no
    /// Xcode, the store holds none, or the turn holds no `xcode`. For a `probe` turn of a run that
    /// names an archive (`xcode_sha256`): that archive alone, with nothing to remove and no
    /// default, when the store holds it.
    pub xcode: Option<XcodeOrder>,
}

/// What a `maintain` with `xcode` carries (`Maintain.xcodes`, `xcode_remove` and
/// `xcode_default` of `hostkeeper.agent.v1`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct XcodeOrder {
    /// The newest releases of the store the host's group keeps (`xcode_keep`), newest first: at
    /// least one.
    pub entries: Vec<agent::XcodeEntry>,
    /// The versions to remove: each installed in its own directory and older than every entry,
    /// oldest first.
    pub remove: Vec<String>,
    /// The version `xcode-select` is to name, one of the entries'; none: leave it.
    pub default: Option<String>,
}

impl Maintain {
    /// The arguments as `hostkeeper.agent.v1` says them.
    fn to_proto(&self) -> agent::Maintain {
        let xcode = self.xcode.clone();
        let (xcodes, xcode_remove, xcode_default) = xcode.map_or_else(Default::default, |x| {
            (x.entries, x.remove, x.default.unwrap_or_default())
        });
        agent::Maintain {
            run_id: self.run_id.clone(),
            action: self.action.into(),
            kinds: self.kinds.iter().map(|kind| i32::from(*kind)).collect(),
            linux_scope: self.linux_scope.into(),
            drain_deadline_secs: self.drain_deadline_secs,
            macos_path: self.macos_path.into(),
            xcodes,
            xcode_remove,
            xcode_default,
            return_secs: self.return_secs,
            macos_major: self.macos_major,
        }
    }
}

impl Order {
    /// The order as `hostkeeper.agent.v1` says it: the verb and its typed arguments, the order
    /// id, and the try (the first, for an `abort` and a `clear_record`, which the daemon keys by
    /// their own order id and not by the service's step record).
    #[must_use]
    pub fn to_proto(&self) -> agent::Order {
        let (order_id, order_try, verb) = match self {
            Self::Update {
                service,
                version,
                digest,
                index_digest,
                order_id,
                order_try,
                target,
            } => (
                order_id,
                *order_try,
                agent::order::Verb::Update(agent::Update {
                    service: service.clone(),
                    version: version.to_string(),
                    package_digest: digest.as_str().to_owned(),
                    index_digest: index_text(index_digest.as_ref()),
                    target: target_of(target.as_ref()),
                }),
            ),
            Self::ForceRollback {
                service,
                version,
                digest,
                index_digest,
                order_id,
                order_try,
                target,
            } => (
                order_id,
                *order_try,
                agent::order::Verb::ForceRollback(agent::ForceRollback {
                    service: service.clone(),
                    version: version.to_string(),
                    package_digest: digest.as_str().to_owned(),
                    index_digest: index_text(index_digest.as_ref()),
                    target: target_of(target.as_ref()),
                }),
            ),
            Self::Abort { service, order_id } => (
                order_id,
                1,
                agent::order::Verb::Abort(agent::Abort {
                    service: service.clone(),
                }),
            ),
            Self::ClearRecord { service, order_id } => (
                order_id,
                1,
                agent::order::Verb::ClearRecord(agent::ClearRecord {
                    service: service.clone(),
                }),
            ),
            Self::Force {
                service,
                version,
                digest,
                index_digest,
                halt_generation,
                order_id,
                order_try,
                target,
            } => (
                order_id,
                *order_try,
                agent::order::Verb::Force(agent::Force {
                    service: service.clone(),
                    version: version.to_string(),
                    package_digest: digest.to_string(),
                    halt_generation: *halt_generation,
                    index_digest: index_text(index_digest.as_ref()),
                    target: target_of(target.as_ref()),
                }),
            ),
            Self::Install {
                service,
                version,
                digest,
                index_digest,
                order_id,
                order_try,
                target,
            } => (
                order_id,
                *order_try,
                agent::order::Verb::Install(agent::Install {
                    service: service.clone(),
                    version: version.to_string(),
                    package_digest: digest.to_string(),
                    index_digest: index_text(index_digest.as_ref()),
                    target: target_of(target.as_ref()),
                }),
            ),
            Self::Uninstall {
                service,
                order_id,
                order_try,
            } => (
                order_id,
                *order_try,
                agent::order::Verb::Uninstall(agent::Uninstall {
                    service: service.clone(),
                }),
            ),
            Self::Maintain {
                maintain,
                order_id,
                order_try,
            } => (
                order_id,
                *order_try,
                agent::order::Verb::Maintain(maintain.to_proto()),
            ),
        };
        agent::Order {
            order_id: order_id.clone(),
            r#try: order_try,
            verb: Some(verb),
        }
    }
}

/// The operator's order for the host `id` at this heartbeat, if one is due: an abort queued for
/// it first, then a clear-record queued for it (each taken, so it is sent once), then a force the
/// coordinator queued for it ([`crate::auto_force`]: a readiness restart or a repair, taken, so it
/// is sent once), then the force of the first of `names` (the order the gate goes by) whose standing
/// force orders the host and is not done there. The force of a package of a host group stands in the group's marks, and
/// a coordinator that holds a group reads no other.
pub(crate) fn next(
    fleet: &mut Fleet,
    state: &OpsState,
    id: &HostId,
    services: &Services,
    names: &[&str],
) -> Option<Order> {
    if fleet.announced(id, ABORT_FEATURE)
        && let Some((service, order_id)) = fleet.take_abort(id)
    {
        return Some(Order::Abort { service, order_id });
    }
    if fleet.announced(id, crate::clear_record::FEATURE)
        && let Some((service, order_id)) = fleet.clear_records.take(id)
    {
        return Some(Order::ClearRecord { service, order_id });
    }
    if !fleet.announced(id, crate::force::FEATURE) {
        return None;
    }
    if let Some((service, force)) = fleet.autos.take(id) {
        let order_try = fleet.next_try(&service, id);
        return Some(force.into_order(service, order_try));
    }
    names.iter().find_map(|service| {
        let force = standing(fleet, state, services, service)?;
        force_for(fleet, service, force, id)
    })
}

/// The standing force of `service`: its group's for a package of a host group; none, in a
/// coordinator that holds a group, for a package of no group; else the service's.
fn standing<'a>(
    fleet: &Fleet,
    state: &'a OpsState,
    services: &Services,
    service: &str,
) -> Option<&'a ForceRecord> {
    match services.get(service).and_then(|def| def.group()) {
        Some(group) => state.host_groups.0.get(group)?.get(service)?.force.as_ref(),
        None if fleet.in_group_mode() => None,
        None => state.services.get(service)?.force.as_ref(),
    }
}

/// Whether a standing force of an operator orders the host `id` to run `service` now: the order
/// [`next`] would send for it.
pub(crate) fn force_orders(
    fleet: &Fleet,
    state: &OpsState,
    services: &Services,
    service: &str,
    id: &HostId,
) -> bool {
    standing(fleet, state, services, service)
        .and_then(|force| force_for(fleet, service, force, id))
        .is_some()
}

/// The order of the standing force `force` of `service` for the host `id`, if it orders the host
/// and the host neither runs the version and is settled there ([`crate::force::settled_at`]: not
/// absent, and no failed update to it), nor is running the force, nor reported a verdict of it. A
/// host that runs the version after an earlier force of it failed is ordered until it reports this
/// force's verdict.
fn force_for(fleet: &Fleet, service: &str, force: &ForceRecord, id: &HostId) -> Option<Order> {
    let host = fleet.get_in(service, id)?;
    let order_id = force.order_id();
    let reported = host
        .beat
        .last_update
        .as_ref()
        .and_then(|last| last.order_id.as_ref())
        .is_some_and(|reported| reported.as_str() == order_id);
    let done = crate::force::settled_at(&host.beat, &force.version)
        || host.beat.updating.as_ref() == Some(&force.version)
        || reported;
    let ordered = force.hosts.iter().any(|host| host == id.as_str());
    let held = !force.include_held && fleet.is_held(service, id);
    // The entry picked for the host ([`crate::picks`]), as the rollout gate picks it; a host
    // picked nothing, or whose installers are not read yet, is not sent the force.
    let picked = crate::picks::order_of(fleet, service, &force.version, id)?;
    let (package, target) = (picked.package, Some(picked.target));
    (ordered && !done && !held).then(|| Order::Force {
        service: service.to_owned(),
        version: force.version.clone(),
        digest: package.digest,
        index_digest: package.index_digest,
        halt_generation: force.halt_generation,
        order_id,
        order_try: fleet.next_try(service, id),
        target,
    })
}
