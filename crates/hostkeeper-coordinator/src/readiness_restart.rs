//! The readiness restart (`docs/design/host-updates.md`, section 3.9): a service whose manifest
//! asks for it (`Manifest.readiness`) is restarted on a host where it runs and does not answer
//! its health URL.
//!
//! The coordinator reads the heartbeats of the host, under the fleet's lock, before the decision
//! of the reply. A service is *unready* in a heartbeat when it is `unhealthy` for the reason
//! `status_non_2xx` or `unreachable` (its units are up and the URL answered no 2xx, or did not
//! answer), the host is not updating it, holds no halt of it of its own, and no halt of the
//! coordinator names the host (or an operator's halt stands), the host is counted for the
//! service, nothing of the host or its group pauses self-healing ([`crate::self_heal::paused`]),
//! the service is not the agent's own, the host's daemon announced [`FEATURE`], and the manifest
//! of the entry the host would be ordered of the version desired for its group has a `readiness`
//! ([`hostkeeper_release::readiness::readiness_of`]). Any heartbeat that is not so ends the
//! window the service has been unready for: [`Tracker`] starts it again at the next that is.
//! The platform the entry is picked by is the one the fleet noted of the host's last heartbeat, so
//! the first heartbeat the coordinator hears of a host starts no window.
//!
//! Once a service has been unready in every heartbeat for `restart_after_secs`, and fewer than
//! `max_restarts_per_hour` restarts of it were ordered on the host in the last hour, the
//! coordinator writes the audit line `readiness_restart` (by `coordinator`, the host, the
//! service, the group and why), and only then queues a `restart` order, which the host's next
//! heartbeat on a transport that carries typed orders is answered with ([`crate::orders::next`]),
//! once, as a `clear_record` is. The window starts again at the restart. With the restarts of the
//! hour used up, it writes `readiness_restart_capped` once, and orders none until an hour after
//! the oldest. A write that fails queues nothing and is tried again at the next heartbeat. The
//! counts are kept in memory: a restart of the coordinator forgets them.
//!
//! The verdict of the order, the service's `last_update` under its order id, is taken out of the
//! heartbeat before any rule reads it ([`Tracker::take_verdicts`]), so it never lifts `failed_here`
//! of a host that failed the desired version, never counts toward a rollback and never becomes the
//! standing verdict. It is acknowledged as any order's. A verdict that is not a success with the
//! reason `restarted` (a refusal among them) is audited `readiness_restart_failed` with its
//! reason, once for each order.

use std::collections::BTreeMap;
use std::time::Duration;

use hostkeeper_release::readiness::readiness_of;
use hostkeeper_wire::HostId;
use hostkeeper_wire::wire::{Health, Heartbeat, Outcome, ServiceBeat, UpdateResult};

use crate::fleet::{Fleet, Node};
use crate::group_scope::Basis;
use crate::halt::COORDINATOR;
use crate::identity::Identity;
use crate::membership::{self, Standing};
use crate::ops::{AuditEntry, HaltOrigin, OpsError, Write};
use crate::self_heal::paused;
use crate::service::Coordinator;
use crate::verdict_file::Heard;

/// The feature a daemon announces to be sent a `restart`.
pub const FEATURE: &str = "restart-v1";

/// The audit action of a restart the coordinator ordered.
pub const ACTION: &str = "readiness_restart";

/// The audit action of the restarts of an hour used up.
pub const ACTION_CAPPED: &str = "readiness_restart_capped";

/// The audit action of a restart the host did not do.
pub const ACTION_FAILED: &str = "readiness_restart_failed";

/// The prefix of every order id [`order_id`] makes.
const ORDER_ID_PREFIX: &str = "readiness-restart-";

/// The health reasons a restart answers: the units are up, and the URL gave no 2xx or no answer.
const RESTARTABLE: [&str; 2] = ["status_non_2xx", "unreachable"];

/// The reason a daemon gives a restart it did.
const RESTARTED: &str = "restarted";

/// The hour the restarts of a service on a host are counted over.
const HOUR: Duration = Duration::from_secs(3600);

/// The order id of the `restart` audited as the entry `seq`.
#[must_use]
pub fn order_id(seq: u64) -> String {
    format!("{ORDER_ID_PREFIX}{seq}")
}

/// Whether `report` is the verdict of a readiness restart: its order id is one [`order_id`]
/// makes, `readiness-restart-` and a number.
#[must_use]
pub(crate) fn is_verdict(report: &UpdateResult) -> bool {
    report.order_id.as_ref().is_some_and(|id| {
        id.as_str()
            .strip_prefix(ORDER_ID_PREFIX)
            .is_some_and(|seq| !seq.is_empty() && seq.bytes().all(|b| b.is_ascii_digit()))
    })
}

/// What the tracker says of a service of a host at a heartbeat.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Due {
    /// Nothing yet: the window is not over, or the cap was said already.
    Wait,
    /// A restart is due: the seconds the service has been unready, and the number of this restart
    /// in the hour.
    Restart { secs: u64, nth: usize },
    /// The cap is reached and not yet said: the seconds the service has been unready.
    Capped { secs: u64 },
}

/// The window of one service on one host.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Watch {
    /// When the coordinator first saw the service unready in the window that is open.
    since: Option<Duration>,
    /// When restarts were ordered, oldest first, not older than an hour at the last look.
    restarts: Vec<Duration>,
    /// Whether the cap was said in this episode.
    capped: bool,
}

/// The readiness restarts of the fleet: per host and service, the window, the restarts of the
/// last hour and whether the cap was said; the orders queued and not yet sent; and the order id
/// of the last verdict audited. Kept in memory only.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Tracker {
    watched: BTreeMap<(HostId, String), Watch>,
    queued: BTreeMap<(HostId, String), String>,
    audited: BTreeMap<(HostId, String), String>,
}

impl Tracker {
    /// Whether an order waits for the host `id` and `service`.
    fn is_queued(&self, id: &HostId, service: &str) -> bool {
        self.queued.contains_key(&(id.clone(), service.to_owned()))
    }

    /// Drops every `restart` queued for the host `id`: its last heartbeat cannot carry one.
    fn drop_queued(&mut self, id: &HostId) {
        self.queued.retain(|(host, _), _| host != id);
    }

    /// Takes a `restart` queued for the host `id`, the first by service name: the service and its
    /// order id. Taken, it is not sent again.
    pub(crate) fn take(&mut self, id: &HostId) -> Option<(String, String)> {
        let key = self.queued.keys().find(|(host, _)| host == id).cloned()?;
        self.queued
            .remove_entry(&key)
            .map(|((_, service), order_id)| (service, order_id))
    }

    /// Ends the window of the host `id` and `service` at `now`: the service is not unready. The
    /// restarts of the last hour are kept, as the cap counts them.
    fn reset(&mut self, id: &HostId, service: &str, now: Duration) {
        let key = (id.clone(), service.to_owned());
        if let Some(watch) = self.watched.get_mut(&key) {
            watch.since = None;
            watch.capped = false;
            watch.restarts.retain(|at| now.saturating_sub(*at) < HOUR);
            if watch.restarts.is_empty() {
                self.watched.remove(&key);
            }
        }
    }

    /// Ends the window of every service of the host `id` that is not in `listed`.
    fn reset_unlisted(&mut self, id: &HostId, listed: &[&str], now: Duration) {
        let gone: Vec<String> = self
            .watched
            .keys()
            .filter(|(host, service)| host == id && !listed.contains(&service.as_str()))
            .map(|(_, service)| service.clone())
            .collect();
        for service in gone {
            self.reset(id, &service, now);
        }
    }

    /// Notes that the service of the host `id` is unready at `now`, for a policy of `after`
    /// seconds and at most `max` restarts an hour, and answers what is due.
    fn observe(&mut self, id: &HostId, service: &str, now: Duration, after: u64, max: u32) -> Due {
        let watch = self
            .watched
            .entry((id.clone(), service.to_owned()))
            .or_default();
        watch.restarts.retain(|at| now.saturating_sub(*at) < HOUR);
        let since = *watch.since.get_or_insert(now);
        let secs = now.saturating_sub(since).as_secs();
        if secs < after {
            return Due::Wait;
        }
        let used = watch.restarts.len();
        if used < usize::try_from(max).unwrap_or(usize::MAX) {
            Due::Restart {
                secs,
                nth: used.saturating_add(1),
            }
        } else if watch.capped {
            Due::Wait
        } else {
            Due::Capped { secs }
        }
    }

    /// Notes that the restart of the service of the host `id` was audited at `now` and is
    /// queued as the order `order_id`: the window starts again.
    fn restarted(&mut self, id: &HostId, service: &str, now: Duration, order_id: String) {
        let key = (id.clone(), service.to_owned());
        let watch = self.watched.entry(key.clone()).or_default();
        watch.restarts.push(now);
        watch.since = Some(now);
        watch.capped = false;
        self.queued.insert(key, order_id);
    }

    /// Notes that the cap of the service of the host `id` was audited.
    fn said_capped(&mut self, id: &HostId, service: &str) {
        let key = (id.clone(), service.to_owned());
        self.watched.entry(key).or_default().capped = true;
    }

    /// Takes the verdict of a restart out of each service entry of `beat` of the host `id`, so that
    /// no rule reads it, and answers each, with its service.
    fn take_verdicts(beat: &mut Heartbeat) -> Vec<(String, UpdateResult)> {
        beat.services
            .iter_mut()
            .flatten()
            .filter_map(|one| {
                let report = one.last_update.take_if(|report| is_verdict(report))?;
                Some((one.name.clone(), report))
            })
            .collect()
    }
}

/// The reason a restart is audited with.
fn why(secs: u64, reason: &str, rest: &str) -> String {
    format!("not ready for {secs} s ({reason}): {rest}")
}

/// What a heartbeat's entry of a service says that a restart reads: the reason it is unready,
/// when it is.
fn unready(one: &ServiceBeat) -> Option<&str> {
    let reason = one.health_reason.as_deref()?;
    (one.health == Health::Unhealthy
        && one.updating.is_none()
        && one.local_halt.is_none()
        && RESTARTABLE.contains(&reason))
    .then_some(reason)
}

impl Coordinator {
    /// Takes the verdicts of the orders an operator or the coordinator gave that say nothing of a
    /// release (a `clear_record`'s, a readiness restart's) out of `beat` of the host `id`, and
    /// answers them, each with its service, to be acknowledged. A restart that was not done is
    /// audited, once.
    pub(crate) fn take_order_verdicts(
        &self,
        fleet: &mut Fleet,
        basis: &Basis<'_>,
        id: &HostId,
        legacy: Option<&str>,
        beat: &mut Heartbeat,
    ) -> Vec<Heard> {
        let mut taken = fleet.clear_records.take_verdicts(id, legacy, beat);
        for (service, report) in Tracker::take_verdicts(beat) {
            let key = (id.clone(), service.clone());
            let ordered = report.order_id.as_ref().map(|id| id.as_str().to_owned());
            let done = report.outcome == Outcome::Succeeded
                && report
                    .reason
                    .as_ref()
                    .is_some_and(|r| r.as_str() == RESTARTED);
            if !done && fleet.readiness.audited.get(&key) != ordered.as_ref() {
                let group = basis.services.get(&service).and_then(|def| def.group());
                let mut entry = AuditEntry::new(COORDINATOR, ACTION_FAILED);
                entry.service = Some(service.clone());
                entry.node_id = Some(id.to_string());
                entry.host_group = group.map(ToString::to_string);
                entry.reason = Some(report.reason.as_ref().map_or_else(
                    || "no_reason".to_owned(),
                    |reason| reason.as_str().to_owned(),
                ));
                match self
                    .ops
                    .try_change(Write::BeforeMemory, entry, |_| Ok::<_, OpsError>(()))
                {
                    Ok(_) => {
                        fleet.readiness.audited.extend(ordered.map(|id| (key, id)));
                    }
                    Err(why) => tracing::error!(
                        service,
                        node_id = %id,
                        %why,
                        "a restart the host did not do could not be audited; its verdict is acknowledged unaudited"
                    ),
                }
            }
            taken.push((service, Some(report)));
        }
        taken
    }

    /// Decides the readiness restarts of the host `who` from its heartbeat `beat`: for each service
    /// it lists, notes whether it is unready ([`crate::readiness_restart`]), and orders a restart
    /// when the window and the cap allow. Under the fleet's lock, before the heartbeat is decided.
    #[allow(
        clippy::too_many_arguments,
        reason = "the fleet, the heartbeat's host and how it is counted, as `reply_to` has them"
    )]
    pub(crate) fn readiness_restarts(
        &self,
        fleet: &mut Fleet,
        basis: &Basis<'_>,
        who: &Identity,
        beat: &Heartbeat,
        node: &Node,
        orders: bool,
        now: Duration,
    ) {
        let listed: Vec<&ServiceBeat> = beat.services.iter().flatten().collect();
        let names: Vec<&str> = listed.iter().map(|one| one.name.as_str()).collect();
        fleet.readiness.reset_unlisted(&who.host_id, &names, now);
        let carries = orders && node.features.iter().any(|name| name == FEATURE);
        if !carries {
            // A restart queued for the host is not kept for a heartbeat that could carry it later.
            fleet.readiness.drop_queued(&who.host_id);
        }
        for one in listed {
            let policy = unready(one)
                .filter(|_| carries && !fleet.is_quiet(now))
                .and_then(|reason| {
                    self.readiness_of(fleet, basis, who, beat, node, one, now)
                        .map(|policy| (reason, policy))
                });
            let Some((reason, (group, after, max))) = policy else {
                fleet.readiness.reset(&who.host_id, &one.name, now);
                continue;
            };
            let due = fleet
                .readiness
                .observe(&who.host_id, &one.name, now, after, max);
            self.act(fleet, who, one, (group, reason, max), due, now);
        }
    }

    /// The readiness policy that applies to the service of `one` on the host `who`, as `(group,
    /// restart_after_secs, max_per_hour)`, when nothing keeps it from being restarted: it is not
    /// the agent's own, the host is counted for it and no halt names it, nothing pauses it, no
    /// order of it is outstanding or waits, and the manifest of the entry the host would be ordered
    /// of the desired version asks for it.
    #[allow(
        clippy::too_many_arguments,
        reason = "the fleet, the heartbeat's host and how it is counted, as `reply_to` has them"
    )]
    fn readiness_of(
        &self,
        fleet: &Fleet,
        basis: &Basis<'_>,
        who: &Identity,
        beat: &Heartbeat,
        node: &Node,
        one: &ServiceBeat,
        now: Duration,
    ) -> Option<(Option<String>, u64, u32)> {
        let service = one.name.as_str();
        let own = beat
            .agent
            .as_ref()
            .is_some_and(|agent| agent.name.as_str() == service);
        let id = &who.host_id;
        let def = basis.services.get(service).filter(|_| !own)?;
        let group = def.group();
        let eligible = self.ops.read(|state| {
            let counted = membership::standing(def, id, node, state, now) == Standing::Counted;
            let named = state.halt_in(group, service).is_some_and(|halt| {
                halt.origin == HaltOrigin::Operator || halt.node_id == id.as_str()
            }) || state
                .halt_seen_in(group, service)
                .iter()
                .any(|seen| seen.node_id == id.as_str());
            counted && !named
        });
        if !eligible
            || paused(def, fleet, id)
            || fleet.is_ordered(service, id, now)
            || fleet.readiness.is_queued(id, service)
        {
            return None;
        }
        let wanted = self.desired_in(basis, service)?;
        let picked = crate::picks::order_of(fleet, service, &wanted.version, id)?;
        let policy = readiness_of(picked.target.target().manifest.as_ref()?)?;
        Some((
            group.map(ToString::to_string),
            policy.restart_after_secs.get(),
            policy.max_per_hour.get(),
        ))
    }

    /// Acts on what is due for the service of `one`: audits, and only then queues the restart; or
    /// audits the cap once.
    #[allow(
        clippy::too_many_arguments,
        reason = "the fleet, the host, the service and what is due"
    )]
    fn act(
        &self,
        fleet: &mut Fleet,
        who: &Identity,
        one: &ServiceBeat,
        (group, reason, max): (Option<String>, &str, u32),
        due: Due,
        now: Duration,
    ) {
        let (action, secs, rest) = match due {
            Due::Wait => return,
            Due::Restart { secs, nth } => (
                ACTION,
                secs,
                format!("restart {nth} of at most {max} in an hour"),
            ),
            Due::Capped { secs } => (
                ACTION_CAPPED,
                secs,
                format!(
                    "{max} restarts in the last hour already; no more until an hour after the oldest"
                ),
            ),
        };
        let id = &who.host_id;
        let written = self.ops.decide_change(Write::BeforeMemory, |_| {
            let mut entry = AuditEntry::new(COORDINATOR, action);
            entry.service = Some(one.name.clone());
            entry.node_id = Some(id.to_string());
            entry.host_group = group;
            entry.reason = Some(why(secs, reason, &rest));
            Ok::<_, OpsError>(entry)
        });
        match written {
            Ok(entry) if action == ACTION => {
                fleet
                    .readiness
                    .restarted(id, &one.name, now, order_id(entry.seq));
            }
            Ok(_) => fleet.readiness.said_capped(id, &one.name),
            Err(why) => tracing::error!(
                service = %one.name,
                node_id = %id,
                action,
                %why,
                "a readiness restart could not be audited: nothing is ordered, and it is tried again at the next heartbeat"
            ),
        }
    }
}

#[cfg(test)]
#[path = "readiness_restart_tracker_tests.rs"]
mod tracker_tests;
