//! Whether the farm has reached the desired version: the answer CI waits for after a
//! release is published.
//!
//! A pure function of the desired state, the fleet the heartbeats built and the time; it
//! stores nothing. A host counts only while it is live (heartbeated within
//! [`crate::fleet::DOWN_AFTER`]); a silent host is `down`, and is not at the desired
//! version whatever it last said.
//!
//! The state is one of four:
//!
//! - `blocked`: some live host failed an update to the desired version and is still behind
//!   it. It stays so until the host is fixed or another version is set (the coordinator
//!   does not tell it again, `decide`).
//! - `converged`: past the quiet start, at least one live counted host, every live counted host
//!   at the desired version, and none updating, failed, still baking or waiting for a promotion.
//!   The last two keep a coordinator that has just restarted, and has heard from few hosts,
//!   from reporting a farm converged. The convergence reads no `min_up`; the update plan does
//!   ([`crate::stages`]).
//! - `halted`: a host reported a failure no version can repair and an operator has not
//!   cleared it. It wins over every other state, and the convergence names the halt
//!   (`halt`: the host, the check and the version); see [`crate::halt`]. A halt the desired
//!   version moved past still holds its hosts, so the service cannot converge until it is
//!   cleared, and it stays `halted` while the other hosts are ordered the new version.
//! - `in_progress`: everything else.
//!
//! A host the desired version's release picks no entry for ([`crate::picks`]: `no_target`,
//! `no_build_for_host`, `installer_dropped`) is not ordered the version and could never reach it:
//! it is left out of every count, as a pair an operator holds is, so it neither blocks the others
//! nor keeps the service from converging. A version no host is picked an entry of has no counted
//! host and is never converged: so is a version with no release kept (one set with a package
//! digest, with a release index, or with neither), which picks every host no entry.
//!
//! A host cordoned for repair ([`Fleet::cordoned_for_repair`], the mark the gate tells
//! `cordoned_for_repair` by, [`crate::decide`]: its repair run's turn has been ordered and has not ended;
//! docs/design/host-health-alerts.md, section 6) is told no version until an operator puts it back,
//! so it could not reach the desired one while cordoned either: it is left out of every count too,
//! live or silent, behind, updating or failed. The convergence names it (`in_repair`), so a
//! converged answer does not hide a host that has not got the version. A host put back is counted
//! again at once, and keeps the service from converging until it reaches the version. A service
//! every host of which is cordoned has no counted host and is never converged.
//!
//! How long a farm has gone without progress is the caller's to judge: it needs the time of
//! the last change, which the coordinator does not keep.

use std::collections::BTreeSet;
use std::time::Duration;

use hostkeeper_wire::HostId;
use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::Outcome;
use serde::Serialize;

use crate::desired::Desired;
use crate::fleet::{Fleet, Host};
use crate::membership::HostCounts;
use crate::ops::Halt;
use crate::services::ServiceDef;

/// Where the farm stands.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    /// Every live host counted runs the desired version, and none is updating, failed, baking
    /// or waiting for a promotion.
    Converged,
    /// A live host failed its update to the desired version.
    Blocked,
    /// A host reported a failure no version can repair and an operator has not cleared it
    /// ([`crate::halt`]), whatever the other hosts say. Nothing is ordered while the desired
    /// version is one the halt was raised for; after that, the hosts that reported it alone are
    /// held ([`crate::halt::HaltScope`]).
    Halted,
    /// Neither.
    InProgress,
}

/// The hosts of one role, by where they stand.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct RoleCounts {
    /// The role (`frontend`, `storage`, `daemon`, `mac-daemon`, or another a definition names).
    pub role: String,
    /// Live and running the desired version.
    pub at_desired: usize,
    /// Live and updating.
    pub updating: usize,
    /// Live, behind, not updating, and the last update to the desired version failed.
    pub failed: usize,
    /// Silent for [`crate::fleet::DOWN_AFTER`] or more.
    pub down: usize,
}

/// The halt a convergence names: the host, the check and the version.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct HaltNote {
    /// The host that reported it.
    pub node_id: String,
    /// The check that failed.
    pub check: String,
    /// The version it was updating to.
    pub target: Version,
}

impl From<Halt> for HaltNote {
    fn from(halt: Halt) -> Self {
        Self {
            node_id: halt.node_id,
            check: halt.check,
            target: halt.target,
        }
    }
}

/// For a desired version set with targets, how many of a service's hosts the release picks an
/// entry for, and how many it picks none for, by why ([`crate::picks`]). A host picked none is in
/// no count of `roles`; a host whose daemon's installers are not read yet is in none here.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct PickCounts {
    /// Picked an entry.
    pub picked: usize,
    /// Of a platform the release has no list for (`no_target`).
    pub no_target: usize,
    /// Not running the service, with no entry its daemon can install (`no_build_for_host`).
    pub no_build_for_host: usize,
    /// Running the service with an installer the release dropped (`installer_dropped`).
    pub installer_dropped: usize,
    /// The node ids of those, in order.
    pub dropped: Vec<String>,
}

/// What CI reads.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Convergence {
    /// The desired version, if one was ever set.
    pub desired: Option<Version>,
    /// The coordinator is still within its quiet period and orders nothing.
    pub quiet: bool,
    /// Where the farm stands.
    pub state: State,
    /// The counts of every role that has a host, in role order.
    pub roles: Vec<RoleCounts>,
    /// The halt that stands, when the state is `halted`: the host, the check and the version.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub halt: Option<HaltNote>,
    /// The hosts that are not counted in `roles`, by why. Left out for a service with no
    /// selector until there is one to count.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hosts: Option<HostCounts>,
    /// For a desired version set with targets, the hosts picked an entry of it and those picked
    /// none ([`crate::picks`]); left out for any other.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub picks: Option<PickCounts>,
    /// The node ids, in order, of the service's hosts cordoned for repair, which are in no count
    /// of `roles`; left out when there is none, and when no desired version was set.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub in_repair: Vec<String>,
    /// The commit this coordinator was built from ([`crate::BUILD_COMMIT`]): what a client
    /// compares with a release before it orders one.
    pub commit: &'static str,
}

impl Convergence {
    /// This convergence of a service that `halt` stops: `halted`, naming the halt.
    #[must_use]
    pub fn halted(self, halt: Halt) -> Self {
        Self {
            state: State::Halted,
            halt: Some(halt.into()),
            ..self
        }
    }
}

fn failed_to_reach(host: &Host, desired: &Desired) -> bool {
    host.beat.version != desired.version
        && host.beat.updating.is_none()
        && host
            .beat
            .last_update
            .as_ref()
            .is_some_and(|r| r.outcome == Outcome::Failed && r.target == desired.version)
}

/// Whether the host `id` of `def` is counted against `desired`: the service is assigned to it
/// ([`Fleet::is_assigned`], the function the order path asks), an operator does not hold the pair,
/// the release did not pick it nothing ([`crate::picks::unpicked`]), and it is not cordoned for
/// repair ([`Fleet::cordoned_for_repair`], what the gate asks).
fn counted(def: &ServiceDef, desired: &Desired, fleet: &Fleet, id: &HostId) -> bool {
    fleet.is_assigned(def, id)
        && !fleet.is_held(&def.name, id)
        && !crate::picks::unpicked(fleet, &def.name, &desired.version, id)
        && !fleet.cordoned_for_repair(id)
}

/// The node ids, in order, of the hosts of `def` that are assigned it and cordoned for repair: the
/// hosts [`counted`] leaves out for their repair alone or with another reason.
fn in_repair(def: &ServiceDef, fleet: &Fleet) -> Vec<String> {
    fleet
        .hosts_of(&def.name)
        .filter(|(id, _)| fleet.is_assigned(def, id) && fleet.cordoned_for_repair(id))
        .map(|(id, _)| id.to_string())
        .collect()
}

fn counts(
    def: &ServiceDef,
    role: &str,
    desired: &Desired,
    fleet: &Fleet,
    now: Duration,
) -> RoleCounts {
    let mine = || {
        fleet
            .hosts_of(&def.name)
            .filter(|(id, _)| counted(def, desired, fleet, id))
            .map(|(_, h)| h)
            .filter(move |h| h.role_name() == role)
    };
    RoleCounts {
        role: role.to_owned(),
        at_desired: mine()
            .filter(|h| h.is_live(now) && h.beat.version == desired.version)
            .count(),
        updating: mine()
            .filter(|h| h.is_live(now) && h.beat.updating.is_some())
            .count(),
        failed: mine()
            .filter(|h| h.is_live(now) && failed_to_reach(h, desired))
            .count(),
        down: mine().filter(|h| !h.is_live(now)).count(),
    }
}

/// The counts of every role that has a counted host of `def` (assigned, not held, listed, not
/// cordoned for repair):
/// the rollout file's roles first, in their order ([`ServiceDef::role_names`]), then any other
/// role, by name, that holds a host an operator's entry assigned (`Services.Assign`); none when
/// no desired state was set.
#[must_use]
pub fn role_counts(
    def: &ServiceDef,
    desired: Option<&Desired>,
    fleet: &Fleet,
    now: Duration,
) -> Vec<RoleCounts> {
    let Some(desired) = desired else {
        return Vec::new();
    };
    let assigned: BTreeSet<&str> = fleet
        .hosts_of(&def.name)
        .filter(|(id, _)| counted(def, desired, fleet, id))
        .map(|(_, h)| h.role_name())
        .collect();
    let base = def.role_names();
    let added = assigned.iter().copied().filter(|role| !base.contains(role));
    base.iter()
        .copied()
        .filter(|role| assigned.contains(role))
        .chain(added)
        .map(|role| counts(def, role, desired, fleet, now))
        .filter(|c| c.at_desired + c.updating + c.failed + c.down > 0)
        .collect()
}

/// Where the hosts of the service `def` stand at `now` against its `desired`, over the hosts
/// that heartbeated the service, that it is assigned to ([`Fleet::is_assigned`]: by the rollout
/// file or an operator's entry), that an operator does not hold ([`Fleet::is_held`]) and that are
/// not cordoned for repair ([`Fleet::cordoned_for_repair`]), which it names (`in_repair`). One
/// rule serves every service: converged when every live member runs the desired version and
/// none is updating, failed, baking or waiting for a promotion; no number of hosts up is
/// required.
#[must_use]
pub fn converge_service(
    def: &ServiceDef,
    desired: Option<&Desired>,
    fleet: &Fleet,
    now: Duration,
) -> Convergence {
    let quiet = fleet.is_quiet(now);
    let Some(desired) = desired else {
        return Convergence {
            desired: None,
            quiet,
            state: State::InProgress,
            roles: Vec::new(),
            halt: None,
            hosts: None,
            picks: None,
            in_repair: Vec::new(),
            commit: crate::BUILD_COMMIT,
        };
    };
    let service = def.name.as_str();
    let roles = role_counts(def, Some(desired), fleet, now);
    let live = fleet
        .hosts_of(service)
        .filter(|(id, h)| h.is_live(now) && counted(def, desired, fleet, id))
        .count();
    let at_desired: usize = roles.iter().map(|c| c.at_desired).sum();
    let clear = roles.iter().all(|c| c.updating == 0 && c.failed == 0);
    // A host still baking, or waiting for its promotion, is not yet a host that took the
    // version. A host not counted (a pair an operator holds, a host cordoned for repair) is left
    // out of every count: it never blocks the others.
    let settled = fleet.hosts_of(service).all(|(id, h)| {
        !h.is_live(now)
            || !counted(def, desired, fleet, id)
            || !(h.beat.promotion_pending
                || fleet.is_baking(service, id, h, &desired.version, def.bake_beats, now))
    });
    let state = if roles.iter().any(|c| c.failed > 0) {
        State::Blocked
    } else if !quiet && live > 0 && at_desired == live && clear && settled {
        State::Converged
    } else {
        State::InProgress
    };
    Convergence {
        desired: Some(desired.version.clone()),
        quiet,
        state,
        roles,
        halt: None,
        hosts: None,
        picks: None,
        in_repair: in_repair(def, fleet),
        commit: crate::BUILD_COMMIT,
    }
}
