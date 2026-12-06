//! Force: the fleet-wide fix, the coordinator's half (design 5.6). `Releases.Force` names a
//! service, a version, a reason and the targets (the whole fleet, a role, or a list of hosts),
//! and orders a hookless `force` at each targeted host's next heartbeat, past the update plan (its
//! stages, its `max_updating` and `min_up`, a pause and the other services' live rollouts), the
//! canary, the bake, a deferral, a bad mark, a halt and a host's failure of the
//! version, so one call may reach every target in the same heartbeat round.
//!
//! [`Coordinator::force`] refuses, before anything changes: the service `hostkeeper`, which
//! updates itself by its own path (`self_service`); a version below the service's `min_version`
//! (`below_min_version`; the floor itself is accepted); a version CI registered no release
//! (a set with targets, a package digest or a release index) for (`no_digest`); a fleet-wide force whose `confirm_service` is not the service
//! (`confirm_mismatch`); a role the service does not run on, or a host the coordinator has not
//! heard from since it started (`unknown_target`).
//!
//! Otherwise, in one commit ([`crate::ops::OpsStore::decide_changes_with`]), it sets the desired
//! version to the target, through the store CI's set writes (the registry keeps the digest, and
//! the floor was checked above), and, with its audit entries in this order: records the force (`force`, by the
//! operator's token, naming the targets and the hosts holding a slot it passed), lifts the
//! bad mark of the target (`unmark_bad`), marks bad each version a targeted host leaves on a
//! downgrade, from the versions those hosts last reported (`mark_bad`), and clears a standing
//! halt (`clear_halt`). It always raises the service's halt generation by one: the order
//! carries it, so a host that holds a halt of the service lifts it.
//!
//! A targeted pair an operator holds is skipped and listed `held`, unless the call sets
//! `include_held`: then it is ordered, for this call only, and no hold is removed. A target
//! whose daemon did not announce [`FEATURE`] is listed `skipped` as `daemon_too_old` and gets
//! nothing from the force; a target the pick finds no entry for ([`crate::picks`]: `no_target`,
//! `no_build_for_host`, `installer_dropped`) is listed `skipped` with that reason, as is every
//! target of a version with no release kept, which orders nothing; a host named in
//! the call that does not run the service is listed `skipped` as `unknown_target`; a target that
//! already runs the version and is settled there ([`settled_at`]: its service is not absent and
//! its last update is no failure of that version) is listed `skipped` as `already_runs_version`,
//! so `targeted` counts the hosts the force sends an order. Each host ordered gets the entry
//! picked for it.
//!
//! The force stands until CI or an operator sets another version ([`end_by_ci`],
//! [`end_by_setter`]) or another force replaces it. While it stands the automatic rollback of the service is suspended
//! ([`crate::reconcile`]) and the pairs it orders take no update slot ([`crate::decide`]) and are
//! no eligible host of the plan ([`crate::stages`]), so the slot accounting is the same when it
//! ends as if it had never been; the new desired version it sets starts the plan over. Its order
//! goes to each host it orders at every heartbeat until the host runs the version and is settled
//! there, is running the force, or reported a verdict of it ([`crate::orders`]); a host that
//! reported the force failed is not ordered again, and a second force orders it again, to the
//! version the first failed at too: a host that failed at its last step stays on the target, absent
//! or with the failure as its last update, and is not settled there.
//!
//! Once the coordinator holds a host group the force is a deployment to groups (`group_force.rs`):
//! it sets the group's desired version and keeps its marks in the group.

use std::collections::BTreeSet;
use std::time::Duration;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::force_request::Targets;
use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::{Health, Heartbeat, Outcome};
use hostkeeper_wire::{HostId, RoleName};
use serde::{Deserialize, Serialize};

use crate::fleet::Fleet;
use crate::holds::marks_of;
use crate::host_groups::GroupName;
use crate::operator::{Caller, entry_proto, valid_reason};
use crate::ops::{AuditBy, AuditEntry, HaltAck, OpsError, OpsState, OpsStore, Write};
use crate::picks::Pick;
use crate::registry::{Digest, IndexRecord, Release};
use crate::releases::Release as Stored;
use crate::service::{Coordinator, kept};
use crate::services::{ServiceDef, Services};
use crate::tokens::Operator;

/// The feature a daemon announces to be sent a `force`. The coordinator advertises it too
/// ([`crate::service::FEATURES`]): a daemon runs a force only while the reply advertises it.
pub const FEATURE: &str = "forced-v1";

/// The service no force may name: hostkeeper updates itself by its own path (design 6.6).
pub const SELF_SERVICE: &str = "hostkeeper";

/// The hosts a force targets, as the call named them.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ForceTargets {
    /// Every host that runs the service.
    Fleet,
    /// Every host of a role that runs the service.
    Role(String),
    /// These hosts, by node id.
    Hosts(Vec<String>),
}

impl ForceTargets {
    /// The targets as the audit says them: `fleet`, `role storage` or `hosts d1,d2`.
    #[must_use]
    pub fn describe(&self) -> String {
        match self {
            Self::Fleet => "fleet".to_owned(),
            Self::Role(role) => format!("role {role}"),
            Self::Hosts(hosts) => format!("hosts {}", hosts.join(",")),
        }
    }
}

/// A force, as the ops file records it while it stands.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ForceRecord {
    /// The version forced.
    pub version: Version,
    /// One more for every force of the service: the force's order id is `force-<generation>`.
    pub generation: u64,
    /// Why, in the operator's words.
    pub reason: String,
    /// The name of the operator's token that forced it.
    pub by: String,
    /// The digest the release of the version is recorded under: the package digest CI
    /// registered for it, the digest of its release index, or, for a version set with targets,
    /// the digest of the release index set beside them, else the SHA-256 of the release's stored
    /// form. No order reads it: each host is ordered the entry picked for it.
    pub digest: Digest,
    /// The record of the release index CI registered for the version, if it registered one. Kept
    /// as it was read and written back so that the file stays readable by the releases before;
    /// no order reads it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_index: Option<IndexRecord>,
    /// The halt generation the order carries.
    pub halt_generation: u64,
    /// The targets as the call named them.
    pub targets: ForceTargets,
    /// The call ordered the held pairs it targeted.
    pub include_held: bool,
    /// The hosts the force orders, by node id.
    pub hosts: Vec<String>,
}

impl ForceRecord {
    /// The order id of the force: `force-<generation>`, the same at every resend.
    #[must_use]
    pub fn order_id(&self) -> String {
        format!("force-{}", self.generation)
    }
}

/// Whom a force orders, as [`plan`] finds them in the fleet.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Plan {
    /// The hosts ordered, by node id.
    pub ordered: Vec<HostId>,
    /// The targeted hosts skipped because an operator holds the pair.
    pub held: Vec<String>,
    /// The other targeted hosts not ordered, each with its reason token (`daemon_too_old`,
    /// `already_runs_version`, `unknown_target`, or the pick's: `no_target`,
    /// `no_build_for_host`, `installer_dropped`).
    pub skipped: Vec<(String, &'static str)>,
    /// The versions the ordered hosts run that are newer than the version forced: a downgrade
    /// leaves them, and they are marked bad.
    pub left: Vec<Version>,
    /// The hosts holding an update slot that the force passes, as `host:service`.
    pub passed: Vec<String>,
}

/// A force names a role the service does not run on, or a host the coordinator has not heard
/// from since it started.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UnknownTarget;

impl From<UnknownTarget> for proto::ReleasesRefusal {
    fn from(UnknownTarget: UnknownTarget) -> Self {
        Self::UnknownTarget
    }
}

/// Whom a force of `def` to `version` with `targets` orders in `fleet` at `now`: the hosts of
/// the service the targets name, less the held pairs (unless `include_held`), the hosts whose
/// daemon did not announce [`FEATURE`], those settled at `version` already ([`settled_at`]) and
/// those the pick finds no entry for. A pure function: it changes nothing.
///
/// # Errors
/// [`UnknownTarget`]: a role `def` does not run on, or a host the fleet has not heard from.
pub fn plan(
    def: &ServiceDef,
    services: &Services,
    version: &Version,
    targets: &ForceTargets,
    include_held: bool,
    fleet: &Fleet,
    now: Duration,
) -> Result<Plan, UnknownTarget> {
    let service = def.name.as_str();
    let mut plan = Plan::default();
    let members = || {
        fleet
            .hosts_in(def)
            .filter(|(_, host)| def.roles.contains(host.role_name()))
    };
    let targeted: Vec<(HostId, &Heartbeat)> = match targets {
        ForceTargets::Fleet => members()
            .map(|(id, host)| (id.clone(), &host.beat))
            .collect(),
        ForceTargets::Role(role) => {
            if !def.roles.contains(role) {
                return Err(UnknownTarget);
            }
            members()
                .filter(|(_, host)| host.role_name() == role.as_str())
                .map(|(id, host)| (id.clone(), &host.beat))
                .collect()
        }
        ForceTargets::Hosts(names) => {
            let mut found = Vec::new();
            for id in names.iter().filter_map(|name| name.parse::<HostId>().ok()) {
                if fleet.node(&id).is_none() {
                    return Err(UnknownTarget);
                }
                match members().find(|(member, _)| **member == id) {
                    Some((_, host)) => found.push((id.clone(), &host.beat)),
                    None => plan.skipped.push((id.to_string(), "unknown_target")),
                }
            }
            found
        }
    };
    for (id, beat) in targeted {
        let running = &beat.version;
        if !include_held && fleet.is_held(service, &id) {
            plan.held.push(id.to_string());
        } else if settled_at(beat, version) {
            plan.skipped.push((id.to_string(), "already_runs_version"));
        } else if let Some(why) = unordered(service, version, &id, fleet) {
            plan.skipped.push((id.to_string(), why));
        } else {
            if !version.at_least(running) && !plan.left.contains(running) {
                plan.left.push(running.clone());
            }
            plan.ordered.push(id);
        }
    }
    for other in services.defs() {
        let name = other.name.as_str();
        for (id, host) in fleet.occupants_in(other) {
            let forced = name == service && plan.ordered.contains(id);
            if !forced && fleet.holds_slot(name, id, host, now) {
                plan.passed.push(format!("{id}:{name}"));
            }
        }
    }
    Ok(plan)
}

/// Whether the host whose beat of the service is `beat` runs `version` and is settled there: it
/// reports the version, its service is not [`Health::Absent`], and its last update is no
/// [`Outcome::Failed`] update to that version. A force that failed at its last step leaves the
/// host on the target (design 5.6), so the version alone does not say the host needs no force of
/// it; a host that is not settled at the version is ordered a force of it again.
pub(crate) fn settled_at(beat: &Heartbeat, version: &Version) -> bool {
    let failed_there = beat
        .last_update
        .as_ref()
        .is_some_and(|last| last.outcome == Outcome::Failed && last.target == *version);
    let _ = (failed_there, Health::Absent);
    beat.version == *version
}

/// Why the force of `service` to `version` orders the host `id` nothing: the pick finds the host
/// no entry ([`crate::picks`]; a host whose daemon's installers are not read yet is ordered, and
/// is sent the force once they are and an entry is picked).
fn unordered(service: &str, version: &Version, id: &HostId, fleet: &Fleet) -> Option<&'static str> {
    match crate::picks::pick(fleet, service, version, id) {
        Pick::Entry(_) | Pick::Unheard => None,
        Pick::NoTarget => Some("no_target"),
        Pick::NoBuildForHost => Some("no_build_for_host"),
        Pick::InstallerDropped => Some("installer_dropped"),
    }
}

/// What a force writes to the ops file, as the call and its [`Plan`] decided it.
struct Forcing<'a> {
    /// The host group whose package is forced; none for a service of the rollout file.
    group: Option<&'a GroupName>,
    service: &'a str,
    version: &'a Version,
    release: &'a Release,
    by: &'a Operator,
    reason: &'a str,
    targets: &'a ForceTargets,
    include_held: bool,
    plan: &'a Plan,
}

impl Forcing<'_> {
    /// The audit's reason of the `force` entry: the operator's reason, the version, the targets
    /// and the slot holders passed.
    fn summary(&self) -> String {
        let passed = if self.plan.passed.is_empty() {
            "none".to_owned()
        } else {
            self.plan.passed.join(",")
        };
        let held = if self.include_held {
            "; include_held"
        } else {
            ""
        };
        format!(
            "{}; version {}; targets {}{held}; passed {passed}",
            self.reason,
            self.version,
            self.targets.describe()
        )
    }

    /// Makes the force's changes to `state` and answers its audit entries, in order: `force`,
    /// then `unmark_bad`, `mark_bad` and `clear_halt` as they apply. For a group's package the
    /// marks are the group's (the halt, the force and their generations) beside the package's
    /// versions marked bad ([`OpsState::edit_marks_in`]), and the entries name the group.
    fn apply(&self, state: &mut OpsState) -> Vec<AuditEntry> {
        let (service, version) = (self.service, self.version);
        let entry = |action: &str, reason: String| {
            let mut entry = AuditEntry::new(self.by, action);
            entry.service = Some(service.to_owned());
            entry.host_group = self.group.map(ToString::to_string);
            entry.reason = Some(reason);
            entry
        };
        let mut entries = vec![entry("force", self.summary())];
        state.edit_marks_in(self.group, service, |marks| {
            marks.force_generation = marks.force_generation.saturating_add(1);
            marks.halt_generation = marks.halt_generation.saturating_add(1);
            if marks.bad.contains(version) {
                marks.bad.retain(|bad| bad != version);
                marks.bad_by_force.retain(|bad| bad != version);
                entries.push(entry("unmark_bad", format!("{version} is forced")));
            }
            for left in &self.plan.left {
                if !marks.bad.contains(left) {
                    marks.bad.push(left.clone());
                    marks.bad_by_force.push(left.clone());
                    entries.push(entry(
                        "mark_bad",
                        format!("{left} is left by the force to {version}"),
                    ));
                }
            }
            if let Some(halt) = marks.halt.take() {
                let seen = std::mem::take(&mut marks.halt_seen);
                for report in std::iter::once(HaltAck::from(halt)).chain(seen) {
                    marks.halt_acked.retain(|ack| ack.node_id != report.node_id);
                    marks.halt_acked.push(report);
                }
                entries.push(entry(
                    "clear_halt",
                    format!("cleared by the force to {version}"),
                ));
            }
            let first = marks.force.take();
            marks.force = Some(ForceRecord {
                version: version.clone(),
                generation: marks.force_generation,
                reason: self.reason.to_owned(),
                by: self.by.name().to_owned(),
                digest: match self.release {
                    Release::Package(digest) => digest.clone(),
                    Release::Index(record) => record.digest.clone(),
                },
                release_index: match self.release {
                    Release::Package(_) => None,
                    Release::Index(record) => Some(record.clone()),
                },
                halt_generation: marks.halt_generation,
                targets: self.targets.clone(),
                include_held: self.include_held,
                hosts: self.plan.ordered.iter().map(ToString::to_string).collect(),
            });
            if first.is_some() {
                marks.force = first;
            }
        });
        entries
    }
}

/// The targets of a force request, checked: a fleet target must confirm the service by name, a
/// role must be a role name, a host list must name one host at least, each a node id.
pub(crate) fn targets_of(
    service: &str,
    targets: Option<Targets>,
) -> Result<ForceTargets, proto::ReleasesRefusal> {
    match targets.ok_or(proto::ReleasesRefusal::InvalidRequest)? {
        Targets::Fleet(fleet) if fleet.confirm_service == service => Ok(ForceTargets::Fleet),
        Targets::Fleet(_) => Err(proto::ReleasesRefusal::ConfirmMismatch),
        Targets::Role(role) => role
            .parse::<RoleName>()
            .map(|role| ForceTargets::Role(role.to_string()))
            .map_err(|_| proto::ReleasesRefusal::InvalidRequest),
        Targets::Hosts(list) => {
            let ids = list
                .node_ids
                .iter()
                .map(|id| id.parse::<HostId>().map(|id| id.to_string()))
                .collect::<Result<BTreeSet<String>, _>>()
                .map_err(|_| proto::ReleasesRefusal::InvalidRequest)?;
            if ids.is_empty() {
                return Err(proto::ReleasesRefusal::InvalidRequest);
            }
            Ok(ForceTargets::Hosts(ids.into_iter().collect()))
        }
    }
}

/// Why a CI set ended no force.
enum Kept {
    /// No force stands, or it is of the version set.
    Standing,
    /// The ops file could not be written.
    Store(OpsError),
}

impl From<OpsError> for Kept {
    fn from(why: OpsError) -> Self {
        Self::Store(why)
    }
}

/// Ends the force of `service` when CI has set a version other than the one forced, `version`,
/// in the run of `workflow`: written first, audited as CI's (`force_ended`). Answers whether a
/// force ended.
///
/// # Errors
/// [`OpsError`]: the ops file could not be written; the force stands.
pub fn end_by_ci(
    ops: &OpsStore,
    service: &str,
    version: &Version,
    workflow: &str,
) -> Result<bool, OpsError> {
    end_by_setter(ops, service, version, crate::reconcile::CI, workflow)
}

/// [`end_by_ci`] for any setter of the desired version: the audit entry `force_ended` is by
/// `actor`, and its reason says the version was set by `set_by`.
///
/// # Errors
/// [`OpsError`]: the ops file could not be written; the force stands.
pub(crate) fn end_by_setter(
    ops: &OpsStore,
    service: &str,
    version: &Version,
    actor: &(impl AuditBy + ?Sized),
    set_by: &str,
) -> Result<bool, OpsError> {
    let ended = ops.decide_change(Write::BeforeMemory, |state| {
        end(state, None, service, version, actor, set_by).ok_or(Kept::Standing)
    });
    match ended {
        Ok(_) => Ok(true),
        Err(Kept::Standing) => Ok(false),
        Err(Kept::Store(why)) => Err(why),
    }
}

/// Ends the standing force of `service` in `state` as [`end_by_setter`] does, and answers the
/// audit entry of the end; `None` when no force of another version stands. A force of a service
/// made for a host group stands in the group.
pub(crate) fn end(
    state: &mut OpsState,
    group: Option<&crate::host_groups::GroupName>,
    service: &str,
    version: &Version,
    actor: &(impl AuditBy + ?Sized),
    set_by: &str,
) -> Option<AuditEntry> {
    let ends = |marks: &mut crate::ops::ServiceOps| {
        marks
            .force
            .take_if(|force| force.version != *version && false)
    };
    let force = match group {
        None => state.services.get_mut(service).and_then(ends),
        Some(_) => state.edit_marks_in(group, service, ends),
    }?;
    let mut entry = AuditEntry::new(actor, "force_ended");
    entry.service = Some(service.to_owned());
    entry.host_group = group.map(ToString::to_string);
    entry.reason = Some(format!(
        "{version} set by {set_by}; the force to {} ends",
        force.version
    ));
    Some(entry)
}

impl Coordinator {
    /// `Releases.Force`: forces `request.service` to `request.version` on the targeted hosts,
    /// for the operator `caller` (the module docs say what it refuses and what it changes).
    ///
    /// # Errors
    /// The refusal, as `ReleasesRefusal`: `unauthorized` or `forbidden` for a caller that is no
    /// operator, then `self_service`, `unknown_service`, `invalid_request`, `confirm_mismatch`,
    /// `below_min_version`, `no_digest`, `unknown_target`; `store_failed` when its commit failed;
    /// `audit_unavailable` when its audit lines could not be appended. A refused force changes
    /// nothing: over the files, whose desired state is written before the ops file, the desired
    /// state is put back as it was.
    pub fn force(
        &self,
        caller: &Caller,
        request: proto::ForceRequest,
    ) -> Result<proto::ForceResponse, proto::ReleasesRefusal> {
        let by = caller.operator()?;
        if self.desired.in_group_mode() {
            return self.force_in_groups(by, request);
        }
        if !request.host_group.is_empty() {
            return Err(proto::ReleasesRefusal::NotInHostGroup);
        }
        if request.service == SELF_SERVICE {
            return Err(proto::ReleasesRefusal::SelfService);
        }
        let def = self
            .services
            .get(&request.service)
            .ok_or(proto::ReleasesRefusal::UnknownService)?;
        let version = Version::parse(&request.version)
            .ok()
            .filter(|version| def.version_scheme.parses(version))
            .ok_or(proto::ReleasesRefusal::InvalidRequest)?;
        let reason = valid_reason(&request.reason).ok_or(proto::ReleasesRefusal::InvalidRequest)?;
        let targets = targets_of(&def.name, request.targets)?;
        if def
            .min_version
            .as_ref()
            .is_some_and(|floor| !version.at_least(floor))
        {
            return Err(proto::ReleasesRefusal::BelowMinVersion);
        }
        // A version set with targets is forced as its release: each host is ordered the entry
        // picked for it ([`crate::picks`]), and the ops file records the release as one digest;
        // the desired state names neither, as CI's set left it. A version registered by a digest
        // or an index alone is forced too, and picks every host nothing.
        let set_with = self.desired.release(&def.name, version.as_str());
        let registered = self.desired.digests(&def.name).get(&version).cloned();
        let release = registered
            .clone()
            .or_else(|| set_with.as_deref().and_then(recorded))
            .ok_or(proto::ReleasesRefusal::NoDigest)?;
        let now = (self.clock)();
        // The fleet's lock is held to the end: no heartbeat decides or rolls back between the
        // plan and the writes, as for CI's set.
        let mut fleet = self.lock_fleet();
        if let Some(set_with) = set_with {
            fleet.picks.keep_one(&def.name, &version, set_with);
        }
        let plan = plan(
            def,
            &self.services,
            &version,
            &targets,
            request.include_held,
            &fleet,
            now,
        )?;
        // The desired state and the force's entries are one commit: a force whose commit fails
        // changes nothing, in storage or in memory. A registered digest comes only with a desired
        // state CI set, so there is one; its limits are kept.
        let before = self
            .desired
            .get(&def.name)
            .ok_or(proto::ReleasesRefusal::NoDigest)?;
        let mut wanted = before;
        wanted.version = version.clone();
        wanted.set_release(registered);
        let marks = self.ops.marks(&def.name);
        let staged = self.desired.stage(&def.name, wanted, |v| kept(&marks, v));
        let forcing = Forcing {
            group: None,
            service: &def.name,
            version: &version,
            release: &release,
            by,
            reason: &reason,
            targets: &targets,
            include_held: request.include_held,
            plan: &plan,
        };
        let entries = self
            .ops
            .decide_changes_with(staged, |state| forcing.apply(state))?;
        fleet.set_marks(marks_of(&self.ops.state()));
        tracing::warn!(
            service = %def.name,
            %version,
            by = by.name(),
            ordered = plan.ordered.len(),
            "a force was ordered: it passes the update plan and the bake"
        );
        Ok(proto::ForceResponse {
            entries: entries.iter().map(entry_proto).collect(),
            held: plan.held,
            targeted: u32::try_from(plan.ordered.len()).unwrap_or(u32::MAX),
            skipped: plan
                .skipped
                .into_iter()
                .map(|(node_id, reason)| proto::SkippedHost {
                    node_id,
                    reason: reason.to_owned(),
                })
                .collect(),
        })
    }
}

/// The release a force of a version set with targets records in the ops file, which names one
/// digest: the digest of the release index set with the targets, else the SHA-256 of the
/// release's stored form.
fn recorded(release: &Stored) -> Option<Release> {
    let stored = crate::ops_file::digest(release.to_json().to_string().as_bytes());
    release
        .index_digest()
        .cloned()
        .or_else(|| Digest::parse(&stored).ok())
        .map(Release::Package)
}

#[path = "group_force.rs"]
mod groups;
