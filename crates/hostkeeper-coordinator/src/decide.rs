//! The reconciling decision: whether to tell one host to update, install or uninstall a service
//! now (`docs/design/host-updates.md`; design 5.4 and 5.7).
//!
//! A pure function of the services, their desired states, the fleet the heartbeats built, the
//! host and the time, decided per host and service. In group mode ([`crate::group_scope`]) the
//! services are the packages of the host's group, made with the group's policy, and the desired
//! states are the group's: the rules are the same. A host runs the services the coordinator
//! assigns to it ([`crate::assignment`]: by its role in the rollout file, with the operator's
//! entries on top), and nothing else: a service not assigned to the host is never ordered,
//! whether the host runs it or not, unless an operator's `Unassign` ordered the host to
//! uninstall it ([`Decision::Uninstall`]). A service the coordinator does not manage, a host an
//! operator excluded, and a pair the fleet has no word of are [`Skip::NotAMember`].
//!
//! An assigned service the host runs is told to update, and one it does not run (it does not
//! list it, or lists it `absent`: staged, never run) is told to install
//! ([`Decision::Install`], with the digest of the entry picked for the host, [`crate::picks`]),
//! under the same rules,
//! checked in this order (an install has no version to be up to date at, and is ordered only to
//! a daemon that announced [`crate::orders::INSTALL_FEATURE`] and lists every service it runs):
//!
//! 1. the coordinator has been up for its quiet start (`--quiet-secs`, by default
//!    [`crate::fleet::QUIET_START`]);
//! 2. the host is not already updating, it is not cordoned for repair (a repair run of its own,
//!    its turn ordered, holds it until an operator puts it back: [`Gate::CordonedForRepair`],
//!    docs/design/host-health-alerts.md section 6), no other service updates on it or has an order
//!    outstanding for it, and it is not in its turn of a maintenance run (a host does one thing at
//!    a time; [`crate::decide_maintenance`]);
//! 3. the host is behind: it does not run the desired version (a rollback is a desired
//!    version older than the one the hosts run, under the same rules, sent as a
//!    `force_rollback` and so only to a daemon that announced it, else [`Skip::Unsupported`]:
//!    [`crate::force_rollback`]), or does not run the service at all;
//! 4. the host did not fail an update or an install to this very version (it is not told
//!    again; setting another version lifts it);
//! 5. the host did not decline an update to this version within its wait
//!    ([`crate::defer`]; a deferral is not a failure, holds no slot, and a new desired
//!    version lifts it);
//! 6. in a host group, an install waits while a package listed before it is not installed on the
//!    host, can be, and was not declined by the host at its desired version (`install_order`,
//!    [`crate::install_order`]), so the host takes no place in
//!    the plan; then the service's update plan lets the host go now ([`crate::stages::gate`]):
//!    its rollout is live, or fewer other services' rollouts are than the coordinator's `--live-rollouts`
//!    (`rollout_elsewhere`); the plan is not paused (`paused`); and the host holds a free place
//!    of the plan's current stage (the hosts that started count first; the free places go to
//!    the eligible hosts that have not started, by node id, passing over a host that is
//!    deferring), else it waits for a later stage (`advance_wait`, `stage_failed`, `baking`,
//!    `stage_wait`). A stage is entered once every host of the stage before it is up at the
//!    desired version and has baked that service's `bake_beats` times ([`crate::bake`]), by the
//!    coordinator itself or, for a manual stage, by an operator ([`crate::rollouts`]);
//! 7. inside the stage, as many hosts of the host's role hold an update slot of the service as
//!    the desired state's `max_updating` of the role lets (`no_slot`), and ordering the host would
//!    not leave fewer live hosts of its role up than its `min_up` (`below_min_up`). A host holds
//!    a slot while updating, while its promotion is pending, after a failed update until it
//!    heartbeats healthy, and from the order the coordinator gave it (an update, an install or an
//!    uninstall) until the host reports it or the order ages out, [`crate::fleet::ORDER_AGE`],
//!    while the host still heartbeats (a silent host keeps it, for at most
//!    [`crate::silent::SILENT_UPDATE_AFTER`]: [`crate::fleet::Fleet::is_ordered`]).
//!    The asking host's own order is never counted against it, so a host asking again under its
//!    own order is told the same again. A host the service no longer counts (excluded, out of its
//!    selector, not announcing it) still holds its slot until its beats or its order's age free
//!    it, the age only while it still heartbeats ([`Fleet::occupants_of`]).
//!
//! A host moved into its group ([`crate::moving`]) is told [`Gate::Moving`] for every package, before
//! every rule above but a halt, until the group's plans admit it and, if its daemon announced
//! `facts-v1`, it has reported the generation of its facts. Once admitted, its installs and
//! updates wait for its uninstalls (`moving`), and the plan's gate (rule 6 from `stages::gate`, and
//! the `rollout_elsewhere` and `no_slot` of an uninstall) is not asked of the packages and
//! versions it was admitted to; every other rule holds as for any host.
//!
//! A version marked bad ([`crate::reconcile`]) is ordered to nobody, whatever the rules above
//! say, and is held at [`Gate::Bad`] after the quiet start; so is a desired version below the
//! minimum version that applies to the host ([`Gate::BelowMinVersion`]: its own, else its
//! role's, never below the rollout file's `min_version`), however it got into the state file:
//! CI's set refuses one below the rollout file's, and a hand edit of the file does not reach a
//! host.
//!
//! An uninstall is ordered to a host that lists the service, is not assigned it, and has an
//! uninstall intent for it, under the halt, the hold, the quiet start, the one update at a time
//! on the host (rule 2) and the other services' live rollouts (`rollout_elsewhere`); in a host
//! group it also takes a slot of the group's `max_updating` (`no_slot`), and a host's intents are
//! offered lowest generation first ([`crate::group_scope`]); one that
//! failed is left for the operator, and one the host declined waits
//! out its backoff, keyed by the version the host runs.
//!
//! A pair an operator holds ([`crate::holds`]: the host, its role at the time of the decision,
//! or the whole fleet) is told nothing, after a halt and the membership check and before every
//! numbered rule above ([`Gate::Held`]): no update, install or uninstall, however far behind it
//! is. It is no eligible host of the plan, takes no slot of rule 7 and never bakes; an update it was running, or an order it was
//! given, when the hold was set still holds its slot until it ends (the order no longer makes
//! the service's rollout live: [`Fleet::order_is_live`]). The pairs a standing force orders
//! ([`crate::force`]) take no slot either.
//!
//! The decision records nothing: the caller notes an order it returns with [`Fleet::order`] or
//! [`Fleet::order_uninstall`], under the same lock, so the next host's decision sees it. A host
//! that asks again while its own order is outstanding is told the same again: its own order
//! never counts against it, and the others' slots have not changed.
//!
//! An update, an install and an uninstall go only as typed orders ([`crate::orders`]): the JSON
//! reply carries no order. A version with no release kept (one set with a package digest, with a
//! release index, or with neither) picks every host no entry ([`crate::picks`]), so it is ordered
//! to nobody. [`decide_why`] is the same decision
//! that also says why it holds. A [`Gate`] is a rule that is closed at this moment and opens by
//! itself or when something changes (the quiet start, the update plan, a slot, a bake, a
//! version marked bad, a halt); a [`Skip`] is a question that does not apply (no desired state,
//! not a member of the service, a host at the desired version, one that failed it, one that
//! declined it, an install the host's agent cannot take or that has no package digest, a version
//! the pick finds no entry of for the host, [`crate::picks`]). [`Why`]
//! is either, spelled in snake case for the status. [`decide_in`] drops the reason.

use std::collections::BTreeMap;
use std::time::Duration;

use hostkeeper_wire::HostId;
use hostkeeper_wire::version::{Version, host_order};
use hostkeeper_wire::wire::{Health, Outcome, Reply};
use serde::Serialize;

use crate::agent_service::runs_itself;
use crate::desired::Desired;
use crate::fleet::{Fleet, Host};
use crate::force_rollback::refused_as_update;
use crate::install_order;
use crate::membership::HEARTBEAT_V2;
use crate::orders::INSTALL_FEATURE;
use crate::registry::Digest;
use crate::services::{ServiceDef, Services};
use crate::stages;

/// What to tell the host `id` about `service` at `now`, given every service's `desired`
/// state, as the JSON reply says it: an update, or nothing (an install and an uninstall go only
/// as typed orders). This is [`decide_why`] without the reason.
#[must_use]
pub fn decide_in(
    services: &Services,
    desired: &BTreeMap<String, Desired>,
    service: &str,
    fleet: &Fleet,
    id: &HostId,
    now: Duration,
) -> Reply {
    match decide_why(services, desired, service, fleet, id, now) {
        Decision::Update { version } => Reply::Update { version },
        Decision::Install { .. }
        | Decision::Uninstall { .. }
        | Decision::Gate(_)
        | Decision::Skip(_) => Reply::Nothing,
    }
}

/// A rule that holds an order back at this moment. The status says it in snake case
/// (`no_slot`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Gate {
    /// The service is halted: a host reported a failure no version can repair and an operator
    /// has not cleared it, and the halt holds this host (every host while the desired version is
    /// one the halt was raised for, else the hosts that reported it: [`crate::halt::HaltScope`]).
    /// Checked before every other rule ([`crate::halt::decide`]).
    Halted,
    /// The host holds a halt of the service of its own (its beat's `local_halt`) that no halt of
    /// this coordinator stands for, under a generation this coordinator has issued: it refuses
    /// every order of the service until a greater one, which `clear_halt` issues. Checked right
    /// after [`Gate::Halted`] ([`crate::halt::decide`]).
    HaltedHere,
    /// As [`Gate::HaltedHere`], under a generation above any this coordinator has issued (another
    /// coordinator's): no generation it sends lifts it but the one `clear_halt` issues past it
    /// ([`crate::operate::past_held`]).
    StaleHaltHere,
    /// An operator holds the pair ([`crate::holds`]): it is ordered nothing until the hold is
    /// released. Checked right after the host is found a member of the service.
    Held,
    /// The desired version is marked bad ([`crate::reconcile`]).
    Bad,
    /// The desired version is below the minimum version that applies to the host: no order
    /// goes below the floor.
    BelowMinVersion,
    /// The host is updating this service.
    Updating,
    /// The host is cordoned for repair: a repair run of its own (the coordinator's, on a
    /// bad-hardware alert) has ordered its turn, and holds it from that order (staging, refused,
    /// draining) or drained, until an operator puts it back
    /// ([`crate::maintenance_runs::Run::cordons_for_repair`]). Before [`Gate::BusyElsewhere`].
    CordonedForRepair,
    /// The host is updating another service or has an order outstanding for one, or is in its turn
    /// of a maintenance run.
    BusyElsewhere,
    /// As many hosts of the host's role hold an update slot of the service as the desired
    /// state's `max_updating` of the role lets ([`crate::stages`]).
    NoSlot,
    /// The coordinator started less than its quiet start (`--quiet-secs`) ago.
    Quiet,
    /// No longer given: a canary is the first stage of the update plan ([`crate::canary`]).
    CanaryWait,
    /// The hosts of the plan's current stage run the desired version, and some have not yet
    /// baked; the host waits for a later stage.
    Baking,
    /// An operator paused the service's update plan (`Rollouts.Pause`).
    Paused,
    /// The host waits for a stage the plan enters only by an operator's `Rollouts.Advance`.
    AdvanceWait,
    /// A host of the plan's current stage failed the desired version and is still eligible; the
    /// host waits for a later stage.
    StageFailed,
    /// The host waits for a later stage while the current one fills and updates.
    StageWait,
    /// Ordering the host would leave fewer live hosts of its role up than the desired state's
    /// `min_up` of the role.
    BelowMinUp,
    /// The service's rollout is not live and other services' are, as many as the coordinator's
    /// `--live-rollouts` lets be.
    RolloutElsewhere,
    /// In a host group ([`crate::group_scope`]): a package listed before this one is not installed
    /// on the host yet, can be, and was not declined by the host at its desired version
    /// ([`crate::install_order`]). The install waits, and takes no place of its plan.
    InstallOrder,
    /// In a host group: a package whose uninstall goes before this one's, because the group listed
    /// it after this one, is still on the host ([`crate::install_order::uninstall_waits`]). The
    /// uninstall waits.
    UninstallOrder,
    /// In a host group: the host was moved into its group and its move has not started or is not
    /// over. It is ordered nothing until the group's plans admit it and its daemon has reported
    /// its facts, and its installs and updates wait for its uninstalls ([`crate::moving`]).
    Moving,
}

/// A question that does not apply to this host and service: there is nothing to decide. The
/// status says it in snake case (`up_to_date`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Skip {
    /// The service has no desired state.
    NoDesired,
    /// The service is not one the coordinator manages or not assigned to the host, an operator
    /// excluded the host from it, or the coordinator has not heard from the host for it (nor,
    /// for one the host does not run, from an agent that lists every service it runs).
    NotAMember,
    /// The host runs the desired version.
    UpToDate,
    /// The host failed an update or an install to the desired version, or the uninstall it is
    /// ordered.
    FailedHere,
    /// The host declined an update to the desired version, or the uninstall it is ordered, and
    /// its wait is not over.
    Deferred,
    /// The pair needs an install or an uninstall, and the host's agent did not announce that it
    /// takes them ([`crate::orders::INSTALL_FEATURE`]); or a rollback, an update to a version
    /// below the one the host runs, and the agent did not announce that it takes the
    /// `force_rollback` ([`crate::force_rollback::FEATURE`]: an earlier daemon, which would refuse
    /// the update `below_running`, or a daemon in its first heartbeat since it started, which
    /// announces it at the next); or the service is the host's agent
    /// itself, whose install of the desired version succeeded while the agent kept running
    /// another, and the agent cannot take an update to the release it installed
    /// ([`crate::agent_service`]): it is ordered the next version set.
    Unsupported,
    /// The pair needs an install, and the desired version has no package digest to install.
    NoDigest,
    /// The desired version's release index lists no package for the host's platform: the host
    /// is not ordered the version, an update or an install. It is no failed update: it counts
    /// as none, halts nothing and rolls nothing back. Nothing decides it now (a release index
    /// is not read); the variant keeps the reason `no_package_for_platform` the status spells.
    NoPackageForPlatform,
    /// The desired version was set with targets and none for the host's platform
    /// ([`crate::picks`]): the host is not ordered the version, as for
    /// [`Self::NoPackageForPlatform`].
    NoTarget,
    /// The desired version's list for the host's platform has no entry whose installer the host's
    /// daemon lists, and the host does not run the service ([`crate::picks`]): no build for this
    /// host, which is not ordered, not missing and not failed.
    NoBuildForHost,
    /// The host runs the service with an installer the desired version's list has no entry of,
    /// or its daemon no longer lists ([`crate::picks`]): it is not ordered the version, since a
    /// host changes a service's installer only by an uninstall.
    InstallerDropped,
}

/// Why a host is told nothing, as the status says it in `hold`: a gate or a skip, each in its own
/// snake case spelling (`"no_slot"`, `"up_to_date"`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub enum Why {
    /// A gate that is closed.
    Gate(Gate),
    /// A question that does not apply.
    Skip(Skip),
}

/// What [`decide_why`] found for one host and service.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Decision {
    /// Tell the host to update to `version`.
    Update {
        /// The desired version.
        version: Version,
    },
    /// Tell the host to install the service at `version`, from the package `digest`.
    Install {
        /// The desired version.
        version: Version,
        /// The digest of its package for the host's platform, as CI set it.
        digest: Digest,
        /// The digest of the release index `digest` was taken from, when CI set an index.
        index_digest: Option<Digest>,
    },
    /// Tell the host, which runs `running` of the service, to uninstall it.
    Uninstall {
        /// The order id of the uninstall the operator's `Unassign` ordered.
        order_id: String,
        /// The version the host runs, which the order is tracked against.
        running: Version,
    },
    /// Tell it nothing: a gate is closed.
    Gate(Gate),
    /// Tell it nothing: the question does not apply.
    Skip(Skip),
}

impl Decision {
    /// Why the host is told nothing, or `None` when it is told to update, install or uninstall.
    #[must_use]
    pub fn why(&self) -> Option<Why> {
        match self {
            Self::Update { .. } | Self::Install { .. } | Self::Uninstall { .. } => None,
            Self::Gate(gate) => Some(Why::Gate(*gate)),
            Self::Skip(skip) => Some(Why::Skip(*skip)),
        }
    }
}

/// The decision for the host `id` about `service` at `now`, with the rule that held when it
/// is not an order, for a service none of whose versions is marked bad. [`decide_in`] drops
/// the reason.
#[must_use]
pub fn decide_why(
    services: &Services,
    desired: &BTreeMap<String, Desired>,
    service: &str,
    fleet: &Fleet,
    id: &HostId,
    now: Duration,
) -> Decision {
    decide_marked(services, desired, &[], service, fleet, id, now)
}

/// [`decide_why`] for a service whose versions `bad` are marked bad: the only implementation
/// of the rules.
#[must_use]
pub fn decide_marked(
    services: &Services,
    desired: &BTreeMap<String, Desired>,
    bad: &[Version],
    service: &str,
    fleet: &Fleet,
    id: &HostId,
    now: Duration,
) -> Decision {
    let Some(def) = services.get(service) else {
        return Decision::Skip(Skip::NotAMember);
    };
    if def.scope.is_some() && fleet.holds_moving(id) {
        return Decision::Gate(Gate::Moving);
    }
    let member = !fleet.is_excluded(service, id) && fleet.is_assigned(def, id);
    if !member
        && !fleet.is_excluded(service, id)
        && let Some(order_id) = fleet.uninstall_order(service, id)
    {
        return uninstall(services, def, desired, fleet, id, order_id, now);
    }
    let Some(want) = desired.get(service) else {
        return Decision::Skip(Skip::NoDesired);
    };
    if !member {
        return Decision::Skip(Skip::NotAMember);
    }
    order_or_hold(services, def, want, desired, bad, fleet, id, now)
}

/// The update or the install the host `id`, assigned `def`, is told, or the first rule that
/// holds it back.
#[expect(
    clippy::too_many_arguments,
    reason = "the inputs of the one decision, passed down from decide_marked"
)]
fn order_or_hold(
    services: &Services,
    def: &ServiceDef,
    desired: &Desired,
    all: &BTreeMap<String, Desired>,
    bad: &[Version],
    fleet: &Fleet,
    id: &HostId,
    now: Duration,
) -> Decision {
    let Considered {
        hold,
        order,
        installed,
        ..
    } = consider(def, desired, bad, fleet, id, now);
    hold.or_else(|| {
        (def.scope.is_some() && fleet.is_moving(id) && fleet.uninstalls_pending(services, id))
            .then_some(Decision::Gate(Gate::Moving))
    })
    .or_else(|| {
        (!installed && install_order::waits(services, def, all, fleet, id, now))
            .then_some(Decision::Gate(Gate::InstallOrder))
    })
    .or_else(|| {
        // A host admitted to the plan at this version has its place: it goes past the gate.
        let admitted = fleet.admitted_at(def, id) == Some(&desired.version);
        stages::gate(services, all, def, desired, fleet, id, now)
            .filter(|_| !admitted)
            .map(Decision::Gate)
    })
    .or(order)
    .unwrap_or(Decision::Skip(Skip::NoDigest))
}

/// What the rules before the plan make of one host and one assigned service.
pub(crate) struct Considered {
    /// The first of those rules that holds the host back.
    pub(crate) hold: Option<Decision>,
    /// The update or install the host is ordered when none does and the plan lets it go.
    order: Option<Decision>,
    /// Whether the host runs the service.
    pub(crate) installed: bool,
    /// Whether the host cannot be ordered the desired version at all, whatever the gates say: its
    /// agent cannot take the order, the release lists nothing for it, or the fleet has no word of
    /// the service from it.
    pub(crate) unreachable: bool,
}

/// What the fleet kept of the service `service` on the host `id`, none for a service the host's
/// last heartbeat no longer lists: that is no word of it.
pub(crate) fn heard<'a>(fleet: &'a Fleet, service: &str, id: &HostId) -> Option<&'a Host> {
    fleet.get_in(service, id).filter(|_| {
        fleet
            .node(id)
            .is_none_or(|node| node.announced.contains_key(service))
    })
}

/// Whether the host `id` runs `service`, at any version, whether or not the service counts the
/// host: the beat of a service an operator excluded the host from, or whose selector no longer
/// takes it, is kept apart from the service's hosts ([`Fleet::occupant`]) and counts too. False
/// for a service the host's last heartbeat no longer lists, as [`heard`] has no word of it.
pub(crate) fn installed_on(fleet: &Fleet, service: &str, id: &HostId) -> bool {
    fleet
        .occupant(service, id)
        .filter(|_| {
            fleet
                .node(id)
                .is_none_or(|node| node.announced.contains_key(service))
        })
        .is_some_and(|h| h.beat.health != Health::Absent)
}

/// The rules of the decision that come before the plan, for the host `id`, the assigned `def`
/// and its desired state, in their order.
pub(crate) fn consider(
    def: &ServiceDef,
    desired: &Desired,
    bad: &[Version],
    fleet: &Fleet,
    id: &HostId,
    now: Duration,
) -> Considered {
    let service = def.name.as_str();
    let host = heard(fleet, service, id);
    // A host the service has no word of is told to install it only when its agent lists every
    // service it runs: from any other, a missing entry says nothing.
    if host.is_none() && !fleet.announced(id, HEARTBEAT_V2) {
        return Considered {
            hold: Some(Decision::Skip(Skip::NotAMember)),
            order: None,
            installed: false,
            unreachable: true,
        };
    }
    let beat = host.map(|h| &h.beat);
    let installed = beat.is_some_and(|b| b.health != Health::Absent);
    // The entry picked for the host ([`crate::picks`]); a version with no release kept picks
    // none.
    let package =
        crate::picks::order_of(fleet, service, &desired.version, id).map(|ordered| ordered.package);
    let unpicked = crate::picks::skip(fleet, service, &desired.version, id);
    let order = if installed {
        Some(Decision::Update {
            version: desired.version.clone(),
        })
    } else {
        package.map(|package| Decision::Install {
            version: desired.version.clone(),
            digest: package.digest,
            index_digest: package.index_digest,
        })
    };
    // A rollback, an update to a version below the one the host runs ([`crate::force_rollback`]).
    let rollback =
        beat.is_some_and(|b| host_order(desired.version.as_str(), b.version.as_str()).is_lt());
    // A refusal of the `update` a coordinator sent for a rollback before it sent `force_rollback`
    // is no failure of the version: the host is ordered the rollback.
    let failed_here = beat.is_some_and(|b| {
        b.last_update.as_ref().is_some_and(|r| {
            r.outcome == Outcome::Failed
                && r.target == desired.version
                && !refused_as_update(r, &b.version)
        })
    });
    // The agent's own service, installed at the desired version by an agent that still runs
    // another: an agent that installs its own release without switching to it (one before the
    // install of `hostkeeper` ran its self-update) cannot take an update to the release it has
    // installed, so it waits for the next one ([`crate::agent_service`]).
    let installed_not_run = installed
        && fleet
            .node(id)
            .is_some_and(|node| runs_itself(node, service))
        && beat.is_some_and(|b| {
            b.version != desired.version
                && b.last_update
                    .as_ref()
                    .is_some_and(|r| r.outcome == Outcome::Succeeded && r.target == desired.version)
        });
    // A rollback goes as a `force_rollback`, which only a daemon that announced it takes: an
    // `update` below the running version is refused `below_running`, and a failed update to the
    // desired version is not ordered again ([`crate::force_rollback`]).
    let rollback_unsupported =
        installed && rollback && !fleet.announced(id, crate::force_rollback::FEATURE);
    let rules = [
        (fleet.is_held(service, id), Decision::Gate(Gate::Held)),
        (fleet.is_quiet(now), Decision::Gate(Gate::Quiet)),
        (bad.contains(&desired.version), Decision::Gate(Gate::Bad)),
        (
            fleet
                .min_version(def, id)
                .is_some_and(|floor| !desired.version.at_least(floor)),
            Decision::Gate(Gate::BelowMinVersion),
        ),
        (
            beat.is_some_and(|b| b.updating.is_some()),
            Decision::Gate(Gate::Updating),
        ),
        (
            fleet.cordoned_for_repair(id),
            Decision::Gate(Gate::CordonedForRepair),
        ),
        (
            fleet.is_busy_besides(service, id, now) || fleet.in_maintenance(id),
            Decision::Gate(Gate::BusyElsewhere),
        ),
        (
            installed && beat.is_some_and(|b| b.version == desired.version),
            Decision::Skip(Skip::UpToDate),
        ),
        (
            (!installed && !fleet.announced(id, INSTALL_FEATURE)) || installed_not_run,
            Decision::Skip(Skip::Unsupported),
        ),
        unpicked.map_or((false, Decision::Skip(Skip::NoDigest)), |why| {
            (true, Decision::Skip(why))
        }),
        (order.is_none(), Decision::Skip(Skip::NoDigest)),
        // After the picks: a host no entry is picked for says why, whatever its daemon takes.
        (rollback_unsupported, Decision::Skip(Skip::Unsupported)),
        (failed_here, Decision::Skip(Skip::FailedHere)),
        (
            fleet
                .deferred_until(service, id, &desired.version, &def.defer_backoff)
                .is_some_and(|until| now < until),
            Decision::Skip(Skip::Deferred),
        ),
    ];
    let hold = rules
        .into_iter()
        .find_map(|(holds, why)| holds.then_some(why));
    let unreachable = (!installed && !fleet.announced(id, INSTALL_FEATURE))
        || installed_not_run
        || rollback_unsupported
        || unpicked.is_some()
        || order.is_none();
    Considered {
        hold,
        order,
        installed,
        unreachable,
    }
}

/// The uninstall of `def` the host `id` is ordered by `order_id`, or the first rule that holds
/// it back: the host must still list the service, and the hold, the quiet start, the one thing
/// at a time on the host (an update, an order or a maintenance turn), its failure or deferral of
/// this uninstall, an uninstall of a package of its group that goes before it (`uninstall_order`)
/// and the other services' live rollouts hold it.
fn uninstall(
    services: &Services,
    def: &ServiceDef,
    all: &BTreeMap<String, Desired>,
    fleet: &Fleet,
    id: &HostId,
    order_id: String,
    now: Duration,
) -> Decision {
    let service = def.name.as_str();
    let Some(host) = fleet
        .occupant(service, id)
        .filter(|_| fleet.lists(id, service))
    else {
        return Decision::Skip(Skip::NotAMember);
    };
    let failed = host.beat.last_update.as_ref().is_some_and(|r| {
        r.outcome == Outcome::Failed
            && r.order_id
                .as_ref()
                .is_some_and(|reported| reported.as_str() == order_id)
    });
    let rules = [
        (fleet.is_held(service, id), Decision::Gate(Gate::Held)),
        (fleet.is_quiet(now), Decision::Gate(Gate::Quiet)),
        (host.beat.updating.is_some(), Decision::Gate(Gate::Updating)),
        (
            fleet.cordoned_for_repair(id),
            Decision::Gate(Gate::CordonedForRepair),
        ),
        (
            fleet.is_busy_besides(service, id, now) || fleet.in_maintenance(id),
            Decision::Gate(Gate::BusyElsewhere),
        ),
        (
            !fleet.announced(id, INSTALL_FEATURE),
            Decision::Skip(Skip::Unsupported),
        ),
        (failed, Decision::Skip(Skip::FailedHere)),
        (
            fleet
                .deferred_until(service, id, &host.beat.version, &def.defer_backoff)
                .is_some_and(|until| now < until),
            Decision::Skip(Skip::Deferred),
        ),
        (
            install_order::uninstall_waits(services, def, fleet, id),
            Decision::Gate(Gate::UninstallOrder),
        ),
    ];
    rules
        .into_iter()
        .find_map(|(holds, why)| holds.then_some(why))
        .or_else(|| {
            // A host admitted to its move has its place in the group: it goes past the gate.
            stages::uninstall_gate(services, all, def, fleet, id, now)
                .filter(|_| !fleet.is_admitted(id))
                .map(Decision::Gate)
        })
        .unwrap_or(Decision::Uninstall {
            order_id,
            running: host.beat.version.clone(),
        })
}
